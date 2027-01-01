import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import Synchronization
import XCTest
@testable import Big_Wallet

@MainActor
protocol PopupTestSupport where Self: XCTestCase {}

extension PopupTestSupport {
    func makeGate() -> TestGate<Void> {
        let gate = TestGate<Void>()
        addTeardownBlock { gate.resolve(()) }
        return gate
    }

    func makeStore(
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws -> ApprovalStoreTestFixture {
        let store = try ApprovalStoreTestFixture(clock: clock)
        addTeardownBlock { try await store.cleanup() }
        return store
    }

    func popupRequestObject(_ request: SafariRequest) -> [String: Any] {
        let body: [String: Any]
        switch request.body {
        case .ethereum(let value):
            var json: [String: Any] = ["address": value.address]
            if let chain = value.currentChainId { json["chainId"] = String.hex(chain, withPrefix: true) }
            if let parameters = value.parameters { json["object"] = parameters }
            body = json
        case .solana(let value):
            var parameters = [String: Any]()
            parameters["message"] = value.message
            parameters["messages"] = value.messages
            parameters["transaction"] = value.transaction
            parameters["options"] = value.sendOptions
            parameters["messageEncoding"] = value.signMessageEncoding == .utf8 ? "utf8" : "hex"
            if value.displayHex { parameters["display"] = "hex" }
            body = ["publicKey": value.publicKey, "object": ["params": parameters]]
        case .unknown:
            body = [:]
        }
        return [
            "id": request.id, "name": request.name, "provider": request.provider.rawValue,
            "body": body, "host": request.host, "configurationKey": request.configurationKey,
            "enqueueAttempt": request.enqueueAttempt, "workflowVersion": ExtensionBridge.workflowVersion,
        ]
    }

    func enqueue(
        _ template: ExtensionBridge.Snapshot,
        in store: ApprovalStoreTestFixture
    ) async throws -> ExtensionBridge.Snapshot {
        let request = try XCTUnwrap(template.request)
        let admitted = try await store.enqueue(rawObject: popupRequestObject(request),
            profileIdentifier: template.handle.profileIdentifier, approvedAccount: request.authorizedAccount)
        if let receipt = template.nativeDeliveryReceipt {
            await store.setNativeDeliveryReceipt(receipt, handle: admitted.handle)
        }
        if template.phase == .approving { try await store.holdForeignClaim(handle: admitted.handle) }
        return try await store.snapshot(handle: admitted.handle)
    }

    func popupController(store: ApprovalStoreTestFixture) -> PopupRequestSessions {
        return makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
    }

    func retryApproval(
        controller: PopupRequestSessions,
        snapshot: ExtensionBridge.Snapshot
    ) async throws -> WireProtocol.JSONObject {
        try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "retryApproval", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: snapshot.handle.profileIdentifier)
    }

    func materializeToken(
        controller: PopupRequestSessions,
        snapshot: ExtensionBridge.Snapshot
    ) async throws -> String {
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let state = try await controller.dispatchPreparedJSON(
            request: request,
            profileIdentifier: snapshot.handle.profileIdentifier
        )
        return try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
    }

    func waitForEvent(
        _ event: String,
        store: ApprovalStoreTestFixture
    ) async throws {
        let observed = expectation(description: event)
        await store.onEvent(event) { observed.fulfill() }
        await fulfillment(of: [observed], timeout: 2)
        guard await store.events().contains(event) else { throw PopupRequestSessionsTestError.timedOut }
    }

    func waitForCondition(_ condition: () -> Bool) async throws {
        guard await expectEventually(condition) else { throw PopupRequestSessionsTestError.timedOut }
    }

    func settleTransactionPreparation(_ session: PopupTransactionSession) async {
        guard session.snapshot.phase == .preparing else { return }
        let finished = expectation(description: "transaction preparation completed")
        let previous = session.onChange
        var fulfilled = false
        session.onChange = {
            previous()
            if session.snapshot.phase != .preparing, !fulfilled {
                fulfilled = true
                finished.fulfill()
            }
        }
        defer { session.onChange = previous }
        await fulfillment(of: [finished], timeout: 2)
    }

    func makeTransactionApprovalSession(
        transaction: TransactionDraft = popupReadyTransaction(),
        prepare: @escaping TransactionApprovalOperations.Prepare = { transaction, _, _ in
            let source = PopupPreparationSource()
            source.ready()
            return source.stream
        },
        preflight: @escaping TransactionApprovalOperations.Preflight
    ) async -> PopupTransactionSession {
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: popupTransactionNetwork(),
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            ),
            operations: TransactionApprovalOperations(
                prepare: prepare,
                preflight: preflight
            )
        )
        session.start()
        await settleTransactionPreparation(session)
        return session
    }

    func popupTransactionDecision(_ transaction: TransactionDraft = popupReadyTransaction()) async throws -> PreflightedTransaction {
        let session = await makeTransactionApprovalSession(transaction: transaction) { _, _ in .safe(popupTransactionEstimate()) }
        defer { session.invalidate() }
        let reservation = try XCTUnwrap(session.reserveForPreflight())
        guard case .approved(let approved) = await session.preflight(reservation) else {
            throw PopupRequestSessionsTestError.expectedApprovedTransaction
        }
        return approved
    }

    func makeExecutionSetup(
        store: ApprovalStoreTestFixture,
        id: Int,
        native: Bool = false,
        signing: Bool = true,
        automaticNonce: String? = nil
    ) async throws -> PopupExecutionSetup {
        let snapshot = try await enqueue(popupSnapshot(
            id: id, provider: .ethereum,
            method: signing ? "signTransaction" : "addEthereumChain"
        ), in: store)
        let action: DappRequestAction
        let decision: DappApprovalDecision
        if signing {
            action = popupTransactionAction()
            var transaction = popupReadyTransaction()
            if let automaticNonce { transaction.setSuggestedNonce(automaticNonce) }
            decision = .transaction(try await popupTransactionDecision(transaction))
        } else {
            action = .addEthereumChain(.init(chainToAdd: popupTestNetwork()))
            decision = .addEthereumChain
        }
        let claim: ExtensionBridge.ApprovalClaim
        let consent: ReviewConsent
        if native {
            consent = try await store.prepareNativeApproval(
                handle: snapshot.handle, decision: decision, action: action
            )
            guard case .claimed(let value) = await store.claimNativeExecution(consent: consent) else { throw CocoaError(.fileWriteUnknown) }
            claim = value
        } else {
            consent = try reviewConsentForTesting(
                snapshot: snapshot, action: action, decision: decision,
                approvedAt: snapshot.createdAt
            )
            guard case .claimed(let value) = await store.claim(handle: snapshot.handle) else {
                throw CocoaError(.fileWriteUnknown)
            }
            claim = value
        }
        let approval = try consent.resolve(
            context: approvalResolutionContextForTesting(
                action: consent.intent.action,
                decision: consent.decision,
                accounts: reviewCatalogForTesting(action: action).orderedAccounts
            )
        ).get()
        return PopupExecutionSetup(snapshot: snapshot, claim: claim, consent: consent, approval: approval)
    }
}

struct PopupExecutionSetup {
    let snapshot: ExtensionBridge.Snapshot
    let claim: ExtensionBridge.ApprovalClaim
    let consent: ReviewConsent
    let approval: ResolvedDappApproval
}

func popupNativeDeliveryOwner(runtime: UUID = UUID()) -> NativeDeliveryOwner {
    NativeDeliveryOwner(
        runtimeInstanceIdentifier: runtime,
        processIdentifier: 42,
        processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
        bundleURL: URL(fileURLWithPath: "/tmp/Big Wallet.app"),
        marketingVersion: "1.0.99",
        buildVersion: "148"
    )!
}

let popupRequestAdmissionDeadline = 2_000_000_900_000

enum PopupRequestSessionsTestError: Error {
    case timedOut
    case expectedApprovedTransaction
}

final class PopupPreparationSource: Sendable {
    let stream: AsyncThrowingStream<TransactionPreparationEvent, Error>
    private let continuation: AsyncThrowingStream<TransactionPreparationEvent, Error>.Continuation

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func yield(_ event: TransactionPreparationEvent) { continuation.yield(event) }
    func yieldPreparedFields(_ transaction: TransactionDraft) {
        yieldPreparedFields(transaction, includingNonce: true)
    }
    func yieldPreparedFields(_ transaction: TransactionDraft, includingNonce: Bool) {
        if includingNonce, let nonce = transaction.nonce { yield(.nonce(nonce)) }
        if let gas = transaction.gas { yield(.gasLimit(gas)) }
        if let fee = transaction.preparedFee {
            yield(.resolvedFee(.init(preparedFee: fee, provenance: transaction.feeProvenance)))
        }
        if let interpretation = transaction.interpretation { yield(.interpretation(interpretation)) }
    }
    func estimate(_ estimate: GasEstimate) { yield(.feeEstimate(estimate)) }
    func ready() { yield(.ready) }
    func fail(_ error: TransactionPreparationFailure) { continuation.finish(throwing: error) }

}

final class PopupCancellationRecorder: Sendable {
    private let cancelled = Mutex(false)
    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
}

final class PopupPreflightSource: Sendable {
    private let result = TestDeferred<TransactionFeePreflightResult>()

    func resolve(_ value: TransactionFeePreflightResult) { result.resolve(.success(value)) }

    func value(cancellation: PopupCancellationRecorder? = nil) async throws -> TransactionFeePreflightResult {
        try await withTaskCancellationHandler {
            try await result.value()
        } onCancel: {
            cancellation?.cancel()
        }
    }
}

func unusedPopupTransactionOperations() -> TransactionApprovalOperations {
    TransactionApprovalOperations(
        prepare: { _, _, _ in
            let source = PopupPreparationSource()
            XCTFail("A nontransaction review must not prepare a transaction")
            return source.stream
        },
        preflight: { _, _ in
            let source = PopupPreflightSource()
            XCTFail("A nontransaction review must not preflight a transaction")
            return try await source.value(cancellation: nil)
        }
    )
}

@MainActor
final class CompactPopupProcessor: DappRequestProcessing {
    private let handler: ((SafariRequest) -> UnboundDappRequestPreparation)?
    private let walletIndependent: Bool
    private let execution: (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult
    private let processor = requestProcessorForTesting(ethereumNetworkResolver: popupApprovalNetwork)

    convenience init(
        walletIndependent: Bool = false,
        handler: @escaping (SafariRequest) -> UnboundDappRequestPreparation
    ) {
        self.init(
            walletIndependent: walletIndependent,
            execute: { _, _, _, permit in approvedFailureForTesting(.userRejected, permit: permit) },
            handler: handler
        )
    }

    init(
        walletIndependent: Bool = false,
        execute: @escaping (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult = { _, _, _, permit in
            approvedFailureForTesting(.userRejected, permit: permit)
        },
        handler: ((SafariRequest) -> UnboundDappRequestPreparation)? = nil
    ) {
        self.walletIndependent = walletIndependent
        self.handler = handler
        self.execution = execute
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
        guard let handler else { return await processor.prepare(binding, catalog: catalog) }
        guard catalog != nil || walletIndependent else {
            return .needsCatalog { _ in self.preparation(handler(binding.request), binding: binding) }
        }
        return preparation(handler(binding.request), binding: binding)
    }

    private func preparation(_ unbound: UnboundDappRequestPreparation, binding: ExtensionBridge.RequestBinding) -> DappRequestPreparation {
        switch unbound {
        case .needsCatalog: return .needsCatalog { _ in .unavailable }
        case .immediate(let resolution): return .immediate(resolution)
        case .approval(let action): return preparationForTesting(binding: binding, action: action)
        case .unavailable: return .unavailable
        }
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        guard permit.consumeExecution() else { return .rollback }
        return await execution(permit.request, permit.approval, signer, permit)
    }
}

@MainActor
final class PreparationRecordingDappRequestProcessor: DappRequestProcessing {
    private let processor: DappRequestProcessor
    private(set) var preparations = 0
    var beforePreparation: (() async -> Void)?

    init(_ processor: DappRequestProcessor = requestProcessorForTesting(ethereumNetworkResolver: popupApprovalNetwork)) {
        self.processor = processor
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
        await beforePreparation?()
        if catalog != nil { preparations += 1 }
        let result = await processor.prepare(binding, catalog: catalog)
        if case .needsCatalog(let resolve) = result {
            return .needsCatalog { catalog in
                self.preparations += 1
                return await resolve(catalog)
            }
        }
        return result
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        await processor.execute(permit: permit, signer: signer)
    }
}

@MainActor
final class CompactPopupAccessProcessor: DappRequestProcessing {
    private let handler: (SafariRequest, WalletReviewCatalog) -> UnboundDappRequestPreparation
    private let execution: (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult

    init(
        execute: @escaping (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult = { _, _, _, permit in
            approvedFailureForTesting(.userRejected, permit: permit)
        },
        handler: @escaping (SafariRequest, WalletReviewCatalog) -> UnboundDappRequestPreparation
    ) {
        self.handler = handler
        self.execution = execute
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) -> DappRequestPreparation {
        guard let catalog else { return .needsCatalog { catalog in self.prepare(binding, catalog: catalog) } }
        switch handler(binding.request, catalog) {
        case .needsCatalog: return .needsCatalog { _ in .unavailable }
        case .immediate(let resolution): return .immediate(resolution)
        case .approval(let action):
            return preparationForTesting(binding: binding, action: action, accounts: catalog.orderedAccounts)
        case .unavailable: return .unavailable
        }
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        guard permit.consumeExecution() else { return .rollback }
        return await execution(permit.request, permit.approval, signer, permit)
    }
}

final class PopupSigningProbe: Sendable {
    private struct State {
        var recordedOperations = [ApprovedWalletSigningOperation]()
        var invalidations = 0
    }
    private let state = Mutex(State())

    var operations: [ApprovedWalletSigningOperation] {
        state.withLock { $0.recordedOperations }
    }

    var retirementCount: Int {
        state.withLock { $0.invalidations }
    }

    private let signing: @MainActor @Sendable (ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure>

    init(sign: @escaping @MainActor @Sendable (ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> = { walletSigningResultForTesting($0) }) {
        signing = sign
    }

    @MainActor
    func sign(_ operation: ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> {
        state.withLock { $0.recordedOperations.append(operation) }
        return await signing(operation)
    }

    func retireSigningMaterial() {
        state.withLock { $0.invalidations += 1 }
    }
}

@MainActor
final class PopupBroadcastSender: SignedTransactionBroadcasting {
    private let ethereum: (String, ResolvedEthereumNetwork) async -> BroadcastResult

    init(
        ethereum: @escaping (String, ResolvedEthereumNetwork) async -> BroadcastResult = { _, _ in
            .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled, dataJSON: nil))))
        }
    ) {
        self.ethereum = ethereum
    }

    func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
        switch request {
        case .ethereum(let signed, _, let network):
            return await ethereum(signed, network)
        case .solana:
            XCTFail("Expected an Ethereum broadcast")
            return .notSubmitted(.solana(.notSubmitted))
        }
    }
}

@MainActor
func popupPreparedBroadcast(
    permit: ExtensionBridge.ApprovedExecutionPermit,
    signer: (any WalletSigning)?
) async -> ApprovedExecutionResult {
    guard let signer,
          case .success(.broadcast(let signed)) = await signer.sign(),
          signed.executionID == permit.executionID else {
        if !Task.isCancelled { XCTFail("Expected a live approved transaction broadcast") }
        return .rollback
    }
    return .broadcast(signed)
}

extension WalletReviewCatalog {
    init(accounts: [SpecificWalletAccount], identity: WalletCatalogIdentity? = nil) {
        self.init(
            identity: identity ?? WalletCatalogIdentity(
                generation: UUID(),
                catalogData: Data("catalog".utf8)
            ),
            orderedAccounts: accounts
        )
    }

    init(account: WalletAccount) {
        self.init(accounts: [SpecificWalletAccount(walletId: "wallet", account: account)])
    }
}

func popupExecutedTransaction(approval: ResolvedDappApproval) -> TransactionDraft? {
    guard case .signing(_, .ethereumTransaction(let checked, _)) = approval.kind else { return nil }
    return checked.transaction
}


final class CompactExecutionLeaseState: Sendable {
    private struct State {
        var held: Bool
        var heldAtDurableCommit = false
        var releasedBeforeBroadcast = false
    }
    private let state: Mutex<State>

    init(held: Bool = true) { state = Mutex(State(held: held)) }
    func acquire() { state.withLock { $0.held = true } }
    var wasHeldAtDurableCommit: Bool { state.withLock { $0.heldAtDurableCommit } }
    var wasReleasedBeforeBroadcast: Bool { state.withLock { $0.releasedBeforeBroadcast } }
    var isReleased: Bool { state.withLock { !$0.held } }
    func observeDurableCommit() { state.withLock { $0.heldAtDurableCommit = $0.heldAtDurableCommit || $0.held } }
    func observeBroadcast() { state.withLock { $0.releasedBeforeBroadcast = !$0.held } }
    func release() { state.withLock { $0.held = false } }
}

extension SafariRequest {
    func response(error: ProviderResponseError) -> ResponseToExtension {
        ResponseToExtension(for: self, payload: .error(error))
    }
}

func popupTestNetwork() -> EthereumNetworkFromDapp {
    EthereumNetworkFromDapp(
        chainId: "0x1234",
        rpcUrls: ["https://rpc.example"],
        blockExplorerUrls: [],
        nativeCurrency: .init(decimals: 18, name: "Test Ether", symbol: "TETH"),
        chainName: "Test Network"
    )
}

func popupTestAccountDescriptor() -> WalletAccountDescriptor {
    WalletAccountDescriptor(walletID: "wallet", account: popupTestAccount())
}

func popupTestAccount() -> WalletAccount {
    WalletAccount(
        address: "0x0000000000000000000000000000000000000042",
        coin: .ethereum,
        derivation: .default,
        derivationPath: "m/44'/60'/0'/0/0",
        publicKey: "",
        extendedPublicKey: ""
    )
}

func popupReadyTransaction(gas: String = "0x5208") -> TransactionDraft {
    TransactionDraft(
        from: popupTestAccount().address,
        to: "0x0000000000000000000000000000000000000002",
        nonce: "0x0",
        gas: gas,
        value: "0x0",
        data: "0x",
        feeIntent: .legacy(gasPrice: 10),
        preparedFee: .legacy(gasPrice: 10),
        feeSource: .automatic
    )
}

func popupPreparedTransaction(_ transaction: TransactionDraft) -> TransactionDraft {
    var prepared = transaction
    prepared.nonce = prepared.nonce ?? "0x0"
    prepared.gas = prepared.gas ?? "0x5208"
    if prepared.preparedFee == nil {
        let requestedFee = prepared.feeIntent.preparedFee
        let fee = requestedFee ?? .legacy(gasPrice: 10)
        prepared.replacePreparedFee(
            fee, provenance: .init(source: requestedFee == nil ? .automatic : .dapp, for: fee)
        )
    }
    return prepared
}

func popupTransactionAction(gas: String = "0x5208") -> DappRequestAction {
    .approveTransaction(.init(
        transaction: popupReadyTransaction(gas: gas),
        resolvedNetwork: .init(network: popupTransactionNetwork(), source: .custom),
        walletId: "wallet", account: popupTestAccount()
    ))
}

@MainActor
func popupImmediateTransactionOperations() -> TransactionApprovalOperations {
    TransactionApprovalOperations(
        prepare: { transaction, _, _ in
            let source = PopupPreparationSource()
            let prepared = popupPreparedTransaction(transaction)
            source.yieldPreparedFields(prepared)
            source.ready()
            return source.stream
        },
        preflight: { transaction, _ in
            let source = PopupPreflightSource()
            source.resolve(.safe(popupTransactionEstimate()))
            return try await source.value(cancellation: nil)
        }
    )
}

func popupSolanaTestAccount() -> WalletAccount {
    WalletAccount(
        address: "11111111111111111111111111111111",
        coin: .solana,
        derivation: .solanaSolana,
        derivationPath: "m/44'/501'/0'/0'",
        publicKey: "",
        extendedPublicKey: ""
    )
}

func popupTransactionNetwork() -> EthereumNetwork {
    EthereumNetwork(
        chainId: 10,
        name: "Test",
        symbol: "ETH",
        nativeCurrencyDecimals: 18,
        rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
        isTestnet: true,
        mightShowPrice: false,
        explorer: nil
    )
}

func popupApprovalNetwork(chainID: Int) -> ApprovalNetworkResolution {
    popupSigningNetwork(chainID: chainID).map(ApprovalNetworkResolution.resolved) ?? .missing
}

private func popupSigningNetwork(chainID: Int) -> ResolvedEthereumNetwork? {
    let network = popupTransactionNetwork()
    guard chainID == network.chainId else { return nil }
    return ResolvedEthereumNetwork(network: network, source: .custom)
}

func popupTransactionEstimate() -> GasEstimate {
    GasEstimate(
        info: nil,
        nextBaseFee: nil,
        currentBaseFee: nil,
        support: .legacy,
        gasPrice: 10,
        endpointChainID: 10
    )
}

func popupSnapshot(
    id: Int,
    profileIdentifier: UUID? = nil,
    createdAt: Date = Date(),
    provider: InpageProvider = .unknown,
    method: String? = nil,
    transactionGas: String = "0x5208",
    revisions: ProviderRevisions = popupRevisions(),
    phase: RequestPhase = .queued,
    nativeDeliveryReceipt: NativeDeliveryReceipt? = nil
) throws -> ExtensionBridge.Snapshot {
    let name: String
    let body: [String: Any]
    switch provider {
    case .ethereum:
        name = method ?? "requestAccounts"
        if name == "signTransaction" {
            body = [
                "address": popupTestAccount().address,
                "chainId": "0xa",
                "object": [
                    "to": "0x0000000000000000000000000000000000000002",
                    "nonce": "0x0", "gas": transactionGas, "value": "0x0", "data": "0x", "gasPrice": "0xa",
                ],
            ]
        } else if name == "addEthereumChain" {
            let network = popupTestNetwork()
            body = [
                "address": popupTestAccount().address, "chainId": "0x1",
                "object": try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any]),
            ]
        } else if name == "signPersonalMessage" {
            body = [
                "address": popupTestAccount().address, "chainId": "0x1",
                "object": ["data": WalletCrypto.hexString(data: Data("reviewed".utf8))],
            ]
        } else {
            body = ["address": popupTestAccount().address]
        }
    case .solana:
        name = method ?? "connect"
        let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: popupSolanaTestAccount().address))
        let wireMessage = WalletCrypto.base58Encode(data: SolanaMessageFixture.wireMessage(
            accountKeys: [publicKey], bodyAfterBlockhash: Data.encodeLength(0)
        ))
        let parameters: [String: Any]
        switch name {
        case "signMessage":
            parameters = ["message": WalletCrypto.hexString(data: Data("reviewed".utf8)), "messageEncoding": "hex"]
        case "signAllTransactions":
            parameters = ["messages": [wireMessage]]
        case "signTransaction", "signAndSendTransaction":
            parameters = ["message": wireMessage]
        default:
            parameters = [:]
        }
        body = [
            "publicKey": popupSolanaTestAccount().address,
            "object": ["params": parameters],
        ]
    case .unknown:
        name = "switchAccount"
        body = [:]
    case .multiple:
        throw CocoaError(.coderInvalidValue)
    }
    let data = try JSONSerialization.data(withJSONObject: [
        "id": id,
        "name": name,
        "provider": provider.rawValue,
        "host": "wallet.example",
        "configurationKey": "https://wallet.example",
        "enqueueAttempt": String(format: "%032x", id),
        "admissionDeadline": popupRequestAdmissionDeadline,
        "workflowVersion": ExtensionBridge.workflowVersion,
        "body": body,
    ])
    var request = try XCTUnwrap(SafariRequest(data: data))
    if provider == .ethereum, name != "requestAccounts" { request.authorizedAccount = popupTestAccountDescriptor() }
    if provider == .solana, name != "connect" {
        request.authorizedAccount = WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount())
    }
    let handle = RequestHandle(
        id: id,
        token: .init(value: UUID()),
        profileIdentifier: profileIdentifier
    )
    let nonce = nativeDeliveryReceipt?.nativeDeliveryNonce ?? NativeDeliveryNonce(value: UUID())
    let state: ExtensionBridge.Snapshot.State
    switch phase {
    case .queued:
        state = .queued(request: request, approval:
            nativeDeliveryReceipt.map { .delivered($0) } ?? .unowned)
    case .approving:
        state = .approving(request: request, nativeApproval: nil)
    case .responded:
        state = .responded
    }
    return ExtensionBridge.Snapshot(
        handle: handle,
        state: state,
        nativeDeliveryNonce: nonce,
        host: request.host,
        configurationKey: request.configurationKey,
        revisions: revisions,
        createdAt: createdAt,
        enqueueAttempt: request.enqueueAttempt,
        sequence: id
    )
}

func popupRevisions(
    ethereum: Int = 0,
    solana: Int = 0
) -> ProviderRevisions {
    guard let revisions = ProviderRevisions(rawValue: [
        "ethereum": ethereum,
        "solana": solana,
    ]) else {
        preconditionFailure("Invalid test revisions")
    }
    return revisions
}

func popupCommand(
    subject: String,
    id: Int,
    requestToken: String? = nil,
    reviewToken: String? = nil,
    payload: [String: Any]? = nil
) throws -> InternalSafariRequest {
    var value: [String: Any] = [
        "subject": subject,
        "id": id,
        "workflowVersion": ExtensionBridge.workflowVersion,
    ]
    value["requestToken"] = requestToken
    value["reviewToken"] = reviewToken
    value["payload"] = payload
    let data = try JSONSerialization.data(withJSONObject: value)
    return try JSONDecoder().decode(InternalSafariRequest.self, from: data)
}

@MainActor
func popupWalletEnvironment(
    reviewCatalog: (@MainActor @Sendable () async -> WalletReviewCatalog?)? = nil,
    unlockWallets: @escaping @MainActor @Sendable (String, WalletSigningScope) async -> WalletUnlockResult = { _, _ in .canceled }
) -> PopupWalletEnvironment {
    let catalog = WalletReviewCatalog(account: popupTestAccount())
    return PopupWalletEnvironment(
        reviewCatalog: reviewCatalog ?? { catalog },
        unlockWallets: unlockWallets
    )
}

@MainActor
extension PopupRequestSessions {
    func dispatchPreparedJSON(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async throws -> WireProtocol.JSONObject {
        var state = await dispatchJSON(request: request, profileIdentifier: profileIdentifier)
        let status = state["status"]
        let deadline = ContinuousClock.now + .seconds(2)
        while let review = state["review"] as? [String: Any],
              review["kind"] as? String == "sendTransaction",
              review["canBackOffRefresh"] as? Bool == false {
            guard ContinuousClock.now < deadline else { throw PopupRequestSessionsTestError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
            state = await dispatchJSON(
                request: try popupCommand(subject: "getApprovalState", id: request.id, requestToken: request.requestToken),
                profileIdentifier: profileIdentifier
            )
        }
        var json = state.json
        json["status"] = status
        return try XCTUnwrap(WireProtocol.JSONObject(json))
    }

    func dispatchJSON(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> WireProtocol.JSONObject {
        let json = popupResponseJSON(await dispatch(request: request, profileIdentifier: profileIdentifier))
        if case .popup(.getPendingRequests) = request.command { return WireProtocol.JSONObject(json)! }
        XCTAssertEqual(Set(json.keys), ["status", "approval"])
        let status = json["status"] as? String
        XCTAssertTrue(["ok", "ignored", "unavailable"].contains(status ?? ""))
        if var approval = json["approval"] as? [String: Any] {
            XCTAssertEqual(approval["id"] as? Int, request.id)
            approval["status"] = status
            return WireProtocol.JSONObject(approval)!
        }
        XCTAssertNotEqual(status, "ok")
        XCTAssertTrue(json["approval"] is NSNull)
        return WireProtocol.JSONObject(json)!
    }
}

@MainActor
func popupExecutionEnvironment(
    requestProcessor: any DappRequestProcessing,
    broadcaster: (any SignedTransactionBroadcasting)? = nil,
    hooks: AuthorityExecutionHooks = .none,
    broadcastTimeoutNanoseconds: UInt64 = DurableApprovalExecutor.defaultBroadcastTimeoutNanoseconds,
    clock: @escaping @MainActor @Sendable () -> Date = Date.init,
    monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    waitForExecutionDeadline: (@MainActor @Sendable (Date) async -> Void)? = nil,
    waitForBroadcastTimeout: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
) -> DurableApprovalExecutor.Environment {
    .init(requestProcessor: requestProcessor, broadcaster: broadcaster ?? RejectingBroadcastForTesting(), hooks: hooks,
        broadcastTimeoutNanoseconds: broadcastTimeoutNanoseconds, clock: clock, monotonicClock: monotonicClock,
        waitForExecutionDeadline: waitForExecutionDeadline, waitForBroadcastTimeout: waitForBroadcastTimeout)
}

@MainActor
func makePopupSessionsForTesting(
    store: any PopupRequestStore,
    walletEnvironment: PopupWalletEnvironment,
    loadsTransactionContext: Bool,
    transactionApprovalOperations: TransactionApprovalOperations? = nil,
    invalidateNetworkCache: @escaping () -> Void = {},
    loadNetworkCatalog: @escaping @MainActor @Sendable () async -> PopupNetworkCatalog? = {
        .init(networks: AuthorityTestNetworks.ordered, customNetworkIDs: Set(AuthorityTestNetworks.custom.map(\.chainId)))
    },
    approvalNetworkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution = { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
    executionEnvironment: DurableApprovalExecutor.Environment,
    presentationEnvironment: PopupApprovalStatePresenter.Environment? = nil,
    customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult = { _ in .unavailable }
) -> PopupRequestSessions {
    let presentation = presentationEnvironment ?? popupPresentationEnvironment()
    let authority = PopupApprovalAuthority(store: store, walletEnvironment: walletEnvironment, loadsTransactionContext: loadsTransactionContext,
        transactionApprovalOperations: transactionApprovalOperations ?? popupImmediateTransactionOperations(),
        invalidateNetworkCache: invalidateNetworkCache, loadNetworkCatalog: loadNetworkCatalog,
        approvalNetworkResolver: approvalNetworkResolver, executionEnvironment: executionEnvironment,
        approvalSubjectTitle: presentation.approvalSubjectTitle,
        customDefinitionResult: customDefinitionResult, messages: ApplicationServices.shared.messages)
    return PopupRequestSessions(authority: authority, presentation: presentation, messages: ApplicationServices.shared.messages)
}

@MainActor
func makePopupNativeFinalizerForTesting(
    store: any NativeApprovalStore,
    executionEnvironment: DurableApprovalExecutor.Environment,
    refreshWalletCatalog: @escaping @MainActor () async -> WalletReviewCatalog?,
    makeSigningPreparation: NativeApprovalFinalizer.SigningPreparationFactory? = nil,
    networkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution = { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
    customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult = { _ in .unavailable }
) -> NativeApprovalFinalizer {
    NativeApprovalFinalizer(store: store, executionEnvironment: executionEnvironment, refreshWalletCatalog: refreshWalletCatalog,
        makeSigningPreparation: makeSigningPreparation ?? { makeSourceWalletSigningPreparationForTesting($0) },
        networkResolver: networkResolver, customDefinitionResult: customDefinitionResult)
}

@MainActor
func popupPresentationEnvironment(metadata: WalletsMetadataService? = nil) -> PopupApprovalStatePresenter.Environment {
    let services = ApplicationServices.shared
    let metadata = metadata ?? services.metadata
    return PopupPresentation.make(prices: services.prices,
        accountName: { metadata.getAccountName(walletId: $0, account: $1) })
}

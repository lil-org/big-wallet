import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

extension StoredRequestTestCase {
    func makeCompletionBridge(gate: ImmediateCompletionGate) -> ExtensionBridge {
        ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: rootURL),
                resolveImmediate: gate.resolve
            )
        ))
    }

    final class ImmediateCompletionGate: Sendable {
        private let entered: XCTestExpectation
        private let released = BlockingTestGate()
        private let callCount = LockedTestValue(0)

        init(entered: XCTestExpectation) {
            self.entered = entered
        }

        var calls: Int { callCount.value }

        func resolve(_ resolution: ImmediateResolution, _ request: SafariRequest) -> ResponseToExtension? {
            if case .ethereumChain = resolution {
                if callCount.increment() == 1 { entered.fulfill() }
                released.wait()
            }
            return resolution.response(for: request, networkResolver: AuthorityTestNetworks.resolver.resolution)
        }

        func open() { released.open() }
    }

    @MainActor
    final class StorageBroadcastSender: SignedTransactionBroadcasting {
        var calls = 0
        var ethereumOutcome: BroadcastResult?

        func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
            calls += 1
            switch request {
            case .ethereum(let signed, _, _):
                return ethereumOutcome ?? .accepted(EthereumSigner.transactionHash(signedTransaction: signed)!)
            case .solana(let signed, _, _, _, _, _):
                return .accepted(SolanaSigner.transactionSignature(signedTransaction: signed)!)
            }
        }
    }

    @MainActor
    final class StorageExecutionProcessor: DappRequestProcessing {
        let broadcasts: Bool
        var calls = 0

        init(broadcasts: Bool) { self.broadcasts = broadcasts }

        func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
            await requestProcessorForTesting().prepare(binding, catalog: catalog)
        }

        func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
            guard permit.consumeExecution() else { return .rollback }
            calls += 1
            if broadcasts {
                guard let signer, case .success(.broadcast(let signed)) = await signer.sign() else { return .rollback }
                return .broadcast(signed)
            }
            guard let completion = ApprovedCompletion.failure(.userRejected, permit: permit) else { return .rollback }
            return .completed(completion)
        }
    }

    final class ReviewedExecution: Sendable {
        let permit: ExtensionBridge.ApprovedExecutionPermit
        let completion: ApprovedCompletion
        let approval: ResolvedDappApproval
        let broadcast: PreparedBroadcast?
        let recovery: ApprovedCompletion?
        private let storedDispatch = Mutex<ExtensionBridge.BroadcastDispatchPermit?>(nil)
        var dispatch: ExtensionBridge.BroadcastDispatchPermit? {
            get { storedDispatch.withLock { $0 } }
            set { storedDispatch.withLock { $0 = newValue } }
        }

        init(
            permit: ExtensionBridge.ApprovedExecutionPermit,
            completion: ApprovedCompletion,
            approval: ResolvedDappApproval,
            broadcast: PreparedBroadcast? = nil,
            recovery: ApprovedCompletion? = nil
        ) {
            self.permit = permit
            self.completion = completion
            self.approval = approval
            self.broadcast = broadcast
            self.recovery = recovery
        }

        var request: SafariRequest { permit.request }
        var executionDeadline: Date { permit.executionDeadline }
        var authority: ExtensionBridge.ExecutionAuthority { permit.authority }
        var handle: RequestHandle { permit.handle }
        var response: ResponseToExtension { completion.response(for: permit)! }
        var recoveryResponse: ResponseToExtension { recovery!.response(for: permit)! }
        func releaseLease() { permit.releaseLease() }
    }

    static func preparedTransactionForStorage(_ action: SendTransactionAction) -> TransactionDraft {
        var transaction = action.transaction
        transaction.nonce = transaction.nonce ?? "0x0"
        transaction.gas = transaction.gas ?? "0x5208"
        let fee = transaction.feeIntent.preparedFee ?? .legacy(gasPrice: 1)
        transaction.replacePreparedFee(fee, provenance: .init(source: .dapp, for: fee))
        transaction.currentBaseFeePerGas = 0
        return transaction
    }

    @MainActor
    static func reviewedConsent(
        _ snapshot: ExtensionBridge.Snapshot,
        approvedAt: Date,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil,
        manualNonce: String? = nil,
        preflightDeadline: ContinuousClock.Instant = TransactionApprovalOperations.decisionDeadline(for: .now),
        nativeReceipt: NativeDeliveryReceipt? = nil
    ) throws -> ReviewConsent {
        let request = try XCTUnwrap(snapshot.request)
        let descriptors = accounts ?? request.authorizedAccount.map { [$0] } ?? []
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: Data()),
            orderedAccounts: descriptors.map(\.specificAccount)
        )
        let ethereumNetworkResolver: @Sendable (Int) -> ApprovalNetworkResolution = { chainID in
            if case .ethereum(let body) = request.body, body.method == .addEthereumChain {
                return .missing
            }
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainID)
        }
        let processor = requestProcessorForTesting(ethereumNetworkResolver: ethereumNetworkResolver)
        guard case .approval(let intent) = prepareRequestSynchronouslyForTesting(processor, binding:
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog, ethereumNetworkResolver: ethereumNetworkResolver
        ) else { throw Failure.expectedValue }
        let action = intent.action
        let decision: DappApprovalDecision
        switch action {
        case .selectAccount, .switchAccount:
            decision = .accountSelection(.init(accounts: descriptors, ethereumNetwork: AuthorityTestNetworks.withChainIdHex(chainID)))
        case .approveMessage(let message):
            decision = .message(.init(
                approvedAccount: .init(walletID: message.walletId, account: message.account),
                solanaCluster: message.solanaClusterOptions == nil ? nil : .mainnetBeta
            ))
        case .approveTransaction(let transaction):
            var prepared = Self.preparedTransactionForStorage(transaction)
            if let automaticNonce { prepared.setSuggestedNonce(automaticNonce) }
            if let manualNonce { prepared.nonce = manualNonce }
            decision = .transaction(try XCTUnwrap(preflightedTransactionForTesting(
                prepared, reviewedNetwork: transaction.resolvedNetwork,
                approvedAccount: .init(walletID: transaction.walletId, account: transaction.account),
                deadline: preflightDeadline
            )))
        case .addEthereumChain: decision = .addEthereumChain
        }
        return try reviewConsentForTesting(
            snapshot: snapshot, action: action, decision: decision,
            approvedAt: approvedAt, nativeReceipt: nativeReceipt ?? snapshot.nativeDeliveryReceipt
        )
    }

    @MainActor
    func reviewedApproval(
        _ claim: ExtensionBridge.ApprovalClaim,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil
    ) throws -> ResolvedDappApproval {
        let store = removalStore()
        guard case .found(let snapshot) = store.execution.load(handle: claim.handle) else { throw Failure.expectedValue }
        let approvedAt: Date
        if case .native(let value, _) = claim.authority { approvedAt = value }
        else { approvedAt = clock.date }
        let consent: ReviewConsent
        if case .native = claim.authority {
            consent = try XCTUnwrap(nativeClaimConsents.value.first(where: { $0.claim == claim })?.consent)
        } else {
            consent = try Self.reviewedConsent(snapshot, approvedAt: approvedAt, accounts: accounts, chainID: chainID, automaticNonce: automaticNonce)
        }
        let descriptors = accounts ?? claim.request.authorizedAccount.map { [$0] } ?? []
        return try consent.resolve(
            context: approvalResolutionContextForTesting(
                action: consent.intent.action,
                decision: consent.decision,
                accounts: descriptors.map(\.specificAccount)
            )
        ).get()
    }

    @MainActor
    func reviewedExecution(
        _ claim: ExtensionBridge.ApprovalClaim,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil,
        in configuredStore: ExtensionRequestFileStore? = nil
    ) async throws -> ReviewedExecution {
        let store = configuredStore ?? removalStore()
        let resolved = try reviewedApproval(claim, accounts: accounts, chainID: chainID, automaticNonce: automaticNonce)
        guard claim.adoptForExecution(),
              case .authorized(let permit) = store.execution.authorize(claim: claim, approval: resolved),
              permit.consumeExecution() else { throw Failure.expectedValue }
        let completion: ApprovedCompletion
        var broadcast: PreparedBroadcast?
        switch permit.approval.kind {
        case .accountSelection:
            completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        case .addEthereumChain:
            completion = try XCTUnwrap(ApprovedCompletion.chainAdded(permit: permit))
        case .signing:
            switch try await walletSigningOutputForTesting(permit: permit, clock: { [clock = clock!] in clock.date }) {
            case .response(let signed):
                completion = signed
            case .broadcast(let signed):
                broadcast = signed
                completion = try XCTUnwrap(broadcast?.recoveryCompletion(for: permit))
            }
        }
        return ReviewedExecution(
            permit: permit, completion: completion, approval: resolved,
            broadcast: broadcast, recovery: broadcast?.recoveryCompletion(for: permit)
        )
    }

    @MainActor
    func completeApprovedSelection(handle: RequestHandle, accounts: [WalletAccountDescriptor], chainID: String = "0x1") async throws -> ExtensionBridge.StoreMutationResult {
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, accounts: accounts, chainID: chainID)
        return await completeReviewedExecution(execution)
    }

    func prepareReviewedBroadcast(
        _ execution: ReviewedExecution,
        in writer: ExtensionBridge? = nil
    ) async -> ExtensionBridge.StoreMutationResult {
        guard let broadcast = execution.broadcast else { return .ownershipLost }
        switch await (writer ?? bridge).prepareBroadcast(permit: execution.permit, broadcast: broadcast) {
        case .prepared(let dispatch):
            execution.dispatch = dispatch
            return .persisted
        case .notSubmitted: return .persisted
        case .ownershipLost: return .ownershipLost
        case .retryablePersistenceFailure: return .retryablePersistenceFailure
        }
    }

    func prepareReviewedBroadcast(
        _ execution: ReviewedExecution,
        in writer: ExtensionRequestFileStore
    ) -> ExtensionBridge.StoreMutationResult {
        guard let broadcast = execution.broadcast else { return .ownershipLost }
        switch writer.execution.prepareBroadcast(permit: execution.permit, broadcast: broadcast) {
        case .prepared(let dispatch):
            execution.dispatch = dispatch
            return .persisted
        case .notSubmitted: return .persisted
        case .ownershipLost: return .ownershipLost
        case .retryablePersistenceFailure: return .retryablePersistenceFailure
        }
    }

    func completeReviewedExecution(
        _ execution: ReviewedExecution,
        result: ApprovedCompletion? = nil,
        in writer: ExtensionRequestFileStore
    ) -> ExtensionBridge.StoreMutationResult {
        writer.completeWithoutNetworkContentionForTesting(permit: execution.permit, result: result ?? execution.completion)
    }

    func completeReviewedExecution(
        _ execution: ReviewedExecution,
        result: ApprovedCompletion? = nil,
        in writer: ExtensionBridge? = nil
    ) async -> ExtensionBridge.StoreMutationResult {
        await (writer ?? bridge).complete(permit: execution.permit, result: result ?? execution.completion)
    }

    func recordNativeDelivery(handle: RequestHandle) async throws -> ExtensionBridge.StoreMutationResult {
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            throw Failure.expectedValue
        }
        let runtime = snapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier ?? UUID()
        return await bridge.recordNativeDeliveryReceipt(
            handle: handle,
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: runtime)
        )
    }

    func nativeConsent(
        handle: RequestHandle,
        approvedAt: Date,
        receipt: NativeDeliveryReceipt? = nil
    ) async throws -> ReviewConsent {
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            throw Failure.expectedValue
        }
        return try await Self.reviewedConsent(snapshot, approvedAt: approvedAt, nativeReceipt: receipt)
    }

    func claimDeliveredNativeExecution(
        in store: ExtensionBridge,
        handle: RequestHandle,
        approvedAt: Date
    ) async -> ExtensionBridge.NativeExecutionClaimResult {
        let snapshot: ExtensionBridge.Snapshot
        switch await store.load(handle: handle) {
        case .found(let value): snapshot = value
        case .missing: return .missing
        case .unavailable: return .unavailable
        }
        if snapshot.phase == .responded { return .responded }
        guard let receipt = snapshot.nativeDeliveryReceipt else { return .ownershipLost }
        guard let consent = try? await Self.reviewedConsent(snapshot, approvedAt: approvedAt, nativeReceipt: receipt) else {
            XCTFail("Expected a reviewable native request")
            return .ownershipLost
        }
        let result = await store.claimNativeExecution(consent: consent)
        if case .claimed(let claim) = result {
            nativeClaimConsents.withValue { $0.append((claim, consent)) }
        }
        return result
    }

    func nativeApproval(
        _ claim: ExtensionBridge.ApprovalClaim
    ) throws -> (approvedAt: Date, context: NativeExecutionContext) {
        guard case .native(let approvedAt, let context) = claim.authority else {
            throw Failure.expectedValue
        }
        return (approvedAt, context)
    }

    @MainActor
    func makeExecutableNativePermit(
        id: Int
    ) async throws -> (
        request: SafariRequest,
        handle: RequestHandle,
        permit: ReviewedExecution
    ) {
        let fixture = try makeTransactionFixture(id: id)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let nativeClaim: ExtensionBridge.ApprovalClaim
        switch await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date) {
        case .claimed(let value):
            nativeClaim = value
        case .ownershipLost, .executing, .responded, .missing, .unavailable, .reviewRequired:
            throw Failure.expectedValue
        }
        let permit = try await reviewedExecution(nativeClaim)
        return (
            fixture.request,
            handle,
            permit
        )
    }
}

import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class SolanaEndpointBindingTests: XCTestCase {
    func testReviewFreezesEndpointBeforeResolverChangesAndBroadcastCheckpoint() async throws {
        let (fixture, snapshot, catalog, account) = try requestFixture()
        let original = SolanaRPCEndpoint(url: URL(string: "https://original.example/devnet")!, allowsAlchemyAuthorization: false)
        let replacement = SolanaRPCEndpoint(url: URL(string: "https://replacement.example/devnet")!, allowsAlchemyAuthorization: true)
        let resolver = MutableEndpoints([.devnet: original])
        guard case .approval(let intent) = await requestProcessorForTesting(solanaEndpoints: resolver).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected a broadcast review") }
        resolver.replace([.devnet: replacement])
        guard case .approveMessage(let action) = intent.action else { return XCTFail("Expected signing options") }
        XCTAssertEqual(action.solanaClusterOptions?.clusters, [.devnet])
        XCTAssertEqual(action.solanaClusterOptions?.suggestedCluster, .devnet)
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptMessage(cluster: .devnet, approvedAt: fixture.now))
        let approval = try consent.resolve(context: .init(accounts: catalog.orderedAccounts)).get()
        guard case .signing(_, .solanaLegacyBroadcast(_, _, .devnet, let endpoint)) = approval.kind else {
            return XCTFail("Expected a frozen Solana endpoint")
        }
        XCTAssertEqual(endpoint, original)
        guard case .claimed(let claim) = fixture.store.execution.claim(handle: snapshot.handle),
              claim.adoptForExecution(),
              case .authorized(let permit) = fixture.store.execution.authorize(claim: claim, approval: approval),
              permit.consumeExecution() else { return XCTFail("Expected execution authority") }
        let signing = makeWalletSigningPreparationForTesting(
            scope: WalletSigningScope(handle: claim.handle, approvedAccount: account, signingDeadline: claim.executionDeadline),
            commit: .native, clock: { fixture.now }
        )
        let session = try await boundWalletSigningSessionForTesting(signing, permit: permit)
        defer { session.invalidate() }
        guard case .broadcast(let broadcast) = try await session.sign().get(),
              case .prepared(let dispatch) = fixture.store.execution.prepareBroadcast(permit: permit, broadcast: broadcast) else {
            return XCTFail("Expected a committed broadcast")
        }
        let sender = RecordingBroadcast()
        _ = await broadcast.dispatch(using: dispatch, broadcaster: sender)
        XCTAssertEqual(sender.endpoints, [original])
        XCTAssertEqual(resolver.reads, Solana.Cluster.allCases.count)
    }

    func testUnavailableSelectedEndpointCannotProduceSigningAuthority() async throws {
        let (fixture, snapshot, catalog, _) = try requestFixture()
        let resolver = MutableEndpoints([.mainnetBeta: .init(url: URL(string: "https://mainnet.example")!, allowsAlchemyAuthorization: false)])
        guard case .approval(let intent) = await requestProcessorForTesting(solanaEndpoints: resolver).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected a review with one available cluster") }
        guard case .approveMessage(let action) = intent.action else { return XCTFail("Expected signing options") }
        let options = try XCTUnwrap(action.solanaClusterOptions)
        XCTAssertEqual(options.clusters, [.mainnetBeta])
        XCTAssertNil(options.suggestedCluster)
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptMessage(cluster: .devnet, approvedAt: fixture.now))
        guard case .failure(.invalidDecision) = consent.resolve(context: .init(accounts: catalog.orderedAccounts)) else {
            return XCTFail("An unavailable cluster must not create a signing payload")
        }
        let nativeReview = NativeApprovalReview(intent: intent)
        XCTAssertNil(nativeReview.makeMessageAuthenticationChallenge(solanaCluster: .devnet))

        resolver.replace([:])
        guard case .unavailable = await requestProcessorForTesting(solanaEndpoints: resolver).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("No endpoint must stop broadcast review preparation") }
    }

    func testBroadcastTimeoutDistinguishesPendingSubmissionFromPendingConfirmation() async throws {
        for confirming in [false, true] {
            let (fixture, snapshot, catalog, account) = try requestFixture(commitment: .confirmed)
            let processor = requestProcessorForTesting()
            guard case .approval(let intent) = await processor.prepare(try XCTUnwrap(snapshot.requestBinding), catalog: catalog),
                  case .claimed(let claim) = fixture.store.execution.claim(handle: snapshot.handle) else {
                return XCTFail("Expected a claimed Solana broadcast")
            }
            let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptMessage(cluster: .devnet, approvedAt: fixture.now))
            let approval = try consent.resolve(context: .init(accounts: catalog.orderedAccounts)).get()
            let signing = makeWalletSigningPreparationForTesting(
                scope: .init(handle: claim.handle, approvedAccount: account, signingDeadline: claim.executionDeadline),
                clock: { fixture.now }
            )
            let timeout = TestGate<Void>()
            let finish = TestGate<Void>()
            defer { timeout.resolve(()); finish.resolve(()) }
            let sender = RecordingBroadcast()
            sender.onSend = { options, onConfirmationStart in
                XCTAssertEqual(options.confirmationCommitment, .confirmed)
                if confirming { onConfirmationStart() }
                timeout.resolve(())
                await finish.wait()
            }
            let executor = DurableApprovalExecutor(store: ExtensionBridge(store: fixture.store), environment: .init(
                requestProcessor: processor, broadcaster: sender, clock: { fixture.now },
                waitForExecutionDeadline: { _ in await finish.wait() },
                waitForClaimObservation: { _ in await finish.wait() },
                waitForBroadcastTimeout: { _ in await timeout.wait() }
            ))
            let outcome = await executor.execute(claim: claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                .ready(consent: consent, signing: signing)
            }, resolve: { _ in .approved(approval) })
            XCTAssertEqual(outcome, .finished(.persisted))
            XCTAssertEqual(sender.signatures.count, 1)
            let signature = try XCTUnwrap(sender.signatures.first)
            guard case .response(let delivery) = fixture.store.delivery.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
            ) else { return XCTFail("Expected a persisted timeout response") }
            let response = try XCTUnwrap(delivery["response"] as? [String: Any])
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, confirming ? -32_005 : -32_603)
            XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[
                confirming ? .solanaConfirmationTimedOut : .transactionSubmissionStatusUnknown
            ])
            XCTAssertEqual((error["data"] as? [String: Any])?["signature"] as? String, signature)
        }
    }

    private func requestFixture(commitment: Solana.Commitment? = nil) throws -> (ApprovedExecutionTestFixture, ExtensionBridge.Snapshot, WalletReviewCatalog, WalletAccountDescriptor) {
        let fixture = try ApprovedExecutionTestFixture()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let publicKey = key.publicKeyData(coin: .solana)
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .solana,
            normalizedAddress: WalletEncoding.base58Encode(data: publicKey), derivationPath: "m/44'/501'/0'/0'")
        try fixture.establishGrant(account)
        let message = SolanaMessageFixture.wireMessage(accountKeys: [publicKey], bodyAfterBlockhash: Data([0]))
        var options = ["cluster": "devnet"]
        options["commitment"] = commitment?.rawValue
        let snapshot = try fixture.enqueue(id: 42, name: "signAndSendTransaction", provider: .solana,
            body: ["publicKey": account.normalizedAddress, "object": ["params": [
                "message": WalletEncoding.base58Encode(data: message), "options": options,
            ]]])
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        return (fixture, snapshot, catalog, account)
    }

    private final class MutableEndpoints: SolanaEndpointResolving {
        private struct State {
            var endpoints: [Solana.Cluster: SolanaRPCEndpoint]
            var reads = 0
        }
        private let state: Mutex<State>

        init(_ endpoints: [Solana.Cluster: SolanaRPCEndpoint]) { state = Mutex(State(endpoints: endpoints)) }
        var reads: Int { state.withLock { $0.reads } }
        func replace(_ endpoints: [Solana.Cluster: SolanaRPCEndpoint]) { state.withLock { $0.endpoints = endpoints } }
        func endpoint(for cluster: Solana.Cluster) -> SolanaRPCEndpoint? {
            state.withLock { state in
                state.reads += 1
                return state.endpoints[cluster]
            }
        }
    }

    private final class RecordingBroadcast: SignedTransactionBroadcasting {
        var endpoints = [SolanaRPCEndpoint]()
        var signatures = [String]()
        var onSend: (@MainActor (Solana.PreparedSendOptions, @Sendable () -> Void) async -> Void)?

        func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
            guard case .solana(_, let signature, _, let endpoint, let options, let onConfirmationStart) = request else {
                XCTFail("Expected a Solana broadcast")
                return .notSubmitted(.solana(.notSubmitted))
            }
            endpoints.append(endpoint)
            signatures.append(signature)
            await onSend?(options, onConfirmationStart)
            return .accepted(signature)
        }
    }
}

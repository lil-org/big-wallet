#if os(macOS)
import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class NativeApprovalDispatchTests: XCTestCase, PopupTestSupport {
    func testNativeCoordinatorOwnsFailedAttemptInterruption() async throws {
        for failure in ["authorization", "completion", "checkpointBefore", "checkpointAfter"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 210, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let request = try XCTUnwrap(snapshot.request)
            let action = nativeIntegrationAction()
            var executions = 0
            var sends = 0
            let notSubmitted = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: request)
                .markingApprovalCommitted()
            let sender = PopupBroadcastSender { _, _ in
                        sends += 1
                        return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))

        }
        let processor = CompactPopupProcessor(execute: { request, _, signer, permit in
                executions += 1
                if failure.hasPrefix("checkpoint") {
                    return await popupPreparedBroadcast(permit: permit, signer: signer)
                }
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { _ in .approval(action) }
            if failure == "authorization" { await store.failNextAuthorization() }
            if failure == "completion" { await store.failNextCompletion() }
            if failure.hasPrefix("checkpoint") {
                await store.failNextCheckpoint(afterWriting: failure == "checkpointAfter")
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                        broadcaster: sender),
                refreshWalletCatalog: {
                    WalletReviewCatalog(account: popupTestAccount())
                },
                    makeSigningPreparation: { makeSourceWalletSigningPreparationForTesting($0) },
                networkResolver: popupApprovalNetwork
            )
            var attempts = 0
            let coordinator = try await makeNativeIntegrationCoordinator(store: store, snapshot: snapshot, action: action) {
                authorization in
                attempts += 1
                let loads = await store.loadCount()
                let result = await finalizer.attempt(consent: authorization)
                let laterLoads = await store.loadCount()
                XCTAssertEqual(loads, laterLoads, "The finalizer must claim directly without a preliminary load")
                XCTAssertEqual(result, .interruptionRequired)
                return result
            }
            coordinator.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
            try await waitForCondition { coordinator.isFinished }
            let observer = await store.makeObserverBridge { io in
                    io.replace = { _, _ in
                        XCTFail("The coordinator must persist interruption before finishing")
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
            let response = await observer.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
            )
            guard case .response(let delivery) = response,
                  let terminal = ResponseToExtension(json: delivery.response.json) else {
                return XCTFail("Expected a terminal response for \(failure)")
            }
            if failure == "checkpointAfter" {
                XCTAssertEqual(terminal.json(messages: .testingEnglish) as NSDictionary,
                               notSubmitted.json(messages: .testingEnglish) as NSDictionary)
                guard case .finished? = coordinator.currentPresentation?.presentation else {
                    return XCTFail("A persisted broadcast checkpoint must remain recoverable")
                }
            } else {
                XCTAssertEqual(terminal.json(messages: .testingEnglish) as NSDictionary, request.response(error: .approvalInterrupted).json(messages: .testingEnglish) as NSDictionary)
                guard case .interrupted? = coordinator.currentPresentation?.presentation else {
                    return XCTFail("Expected the interrupted presentation")
                }
            }
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(executions, failure == "authorization" ? 0 : 1)
            XCTAssertEqual(sends, 0)
        }
    }

    func testNativeCoordinatorRequiresFreshReviewAfterDeliveryOwnerIsCleared() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 211, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let action = nativeIntegrationAction()
        let processor = CompactPopupProcessor(execute: { request, _, _, permit in
            XCTFail("A cleared receipt cannot authorize execution")
            return approvedFailureForTesting(.internalError, permit: permit)
        }) { _ in .approval(action) }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
            networkResolver: popupApprovalNetwork
        )
        let observer = await store.makeObserverBridge()
        let coordinator = try await makeNativeIntegrationCoordinator(store: store, snapshot: snapshot, action: action) {
            authorization in
            let cleared = await observer.clearNativeDeliveryReceipt(
                handle: authorization.binding.handle, nativeDeliveryNonce: authorization.nativeReceipt!.nativeDeliveryNonce,
                runtimeInstanceIdentifier: authorization.nativeReceipt!.owner.runtimeInstanceIdentifier
            )
            XCTAssertEqual(cleared, .persisted)
            let result = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(result, .interruptionRequired)
            return result
        }
        coordinator.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
        try await waitForCondition { coordinator.isFinished }
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
        let response = await store.response(handle: snapshot.handle)
        XCTAssertNil(response)
        let retained = try await store.snapshot(handle: snapshot.handle)
        guard case .queued(_, .unowned) = retained.state else {
            return XCTFail("A cleared delivery must require fresh review")
        }
    }

    func testReleasedNativeCoordinatorCannotReplayFailedClaimOrCheckpoint() async throws {
        for failure in ["authorization", "checkpointBefore", "checkpointAfter"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 212, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let request = try XCTUnwrap(snapshot.request)
            let action = nativeIntegrationAction()
            let notSubmitted = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: request)
                .markingApprovalCommitted()
            var retired = false
            let workAfterRelease = expectation(description: "retired coordinator cannot resume work")
            workAfterRelease.isInverted = true
            let finalizerReturned = expectation(description: "retired finalizer returned")
            var executions = 0
            var sends = 0
            let sender = PopupBroadcastSender { _, _ in
                    if retired { workAfterRelease.fulfill() }
                    sends += 1
                    return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))

        }
        let processor = CompactPopupProcessor(execute: { request, _, signer, permit in
                if retired { workAfterRelease.fulfill() }
                executions += 1
                return await popupPreparedBroadcast(permit: permit, signer: signer)
            }) { _ in .approval(action) }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                        broadcaster: sender),
                refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                    makeSigningPreparation: { makeSourceWalletSigningPreparationForTesting($0) },
                networkResolver: popupApprovalNetwork
            )
            var coordinator: NativeApprovalCoordinator?
            weak var weakCoordinator: NativeApprovalCoordinator?
            if failure == "authorization" {
                await store.failNextAuthorization()
                await store.setAuthorizationHook { coordinator = nil }
            } else {
                await store.failNextCheckpoint(afterWriting: failure == "checkpointAfter")
            }
            let completed = expectation(description: "attempt completed")
            let gate = makeGate()
            var captured: ReviewConsent?
            var presentations = 0
            coordinator = try await makeNativeIntegrationCoordinator(
                store: store, snapshot: snapshot, action: action,
                onPresentation: {
                    if retired { workAfterRelease.fulfill() }
                    presentations += 1
                }
            ) { authorization in
                captured = authorization
                let result = await finalizer.attempt(consent: authorization)
                XCTAssertEqual(result, .interruptionRequired)
                completed.fulfill()
                await gate.wait()
                finalizerReturned.fulfill()
                return result
            }
            weakCoordinator = coordinator
            coordinator?.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
            await fulfillment(of: [completed], timeout: 2)
            if failure == "authorization" { XCTAssertNil(weakCoordinator) }
            coordinator = nil
            retired = true
            XCTAssertNil(weakCoordinator)
            let presentationCount = presentations
            let observer = await store.makeObserverBridge()
            let response = await observer.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
            )
            guard case .response(let delivery) = response else {
                return XCTFail("Expected orphaned execution recovery")
            }
            let expected = failure == "checkpointAfter" ? notSubmitted : request.response(error: .approvalInterrupted)
            XCTAssertEqual(delivery.response.json as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            let authorization = try XCTUnwrap(captured)
            let repeated = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(repeated, .responseReady)
            gate.resolve(())
            await fulfillment(of: [finalizerReturned], timeout: 2)
            await fulfillment(of: [workAfterRelease], timeout: 0.1)
            XCTAssertEqual(presentations, presentationCount)
            XCTAssertEqual(executions, failure == "authorization" ? 0 : 1)
            XCTAssertEqual(sends, 0)
            await store.setAuthorizationHook {}
        }
    }

    private func nativeIntegrationAction() -> DappRequestAction {
        popupTransactionAction()
    }

    private func makeNativeIntegrationCoordinator(
        store: ApprovalStoreTestFixture,
        snapshot: ExtensionBridge.Snapshot,
        action: DappRequestAction,
        onPresentation: @escaping () -> Void = {},
        attempt: @escaping @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result
    ) async throws -> NativeApprovalCoordinator {
        guard case .approveTransaction(let transfer) = action else { throw PopupRequestSessionsTestError.expectedApprovedTransaction }
        let transaction = try await popupTransactionDecision(transfer.transaction)
        let coordinator = NativeApprovalCoordinator(
            handle: snapshot.handle, nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            store: store.bridge,
            environment: nativeApprovalEnvironmentForTesting(
                now: Date.init, authorityID: NativeApprovalTestAuthorization.authorityID, wait: { _ in await Task.yield() },
                prepare: { binding, _ in preparationForTesting(binding: binding, action: action) },
                attemptNativeDecision: attempt
            )
        )
        coordinator.onEvent = { [weak coordinator] (event: NativeApprovalCoordinator.Event) in
            switch event {
            case .authenticationRequired:
                coordinator?.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
            case .presentationChanged:
                onPresentation()
                if case .approval(let review)? = coordinator?.currentPresentation?.presentation {
                    guard let challenge = review.makeTransactionAuthenticationChallenge(transaction: transaction.review) else {
                        return XCTFail("The live transaction review must issue an authentication challenge")
                    }
                    coordinator?.approveTransaction(transaction, review: review,
                        authorization: NativeApprovalTestAuthorization.grant(challenge))
                }
            }
        }
        return coordinator
    }
}
#endif

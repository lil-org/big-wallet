import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupAuthenticationTests: XCTestCase, PopupTestSupport {
    func testAuthenticationCancellationReleasesClaimAndReturnsToReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 6, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let processor = CompactPopupProcessor { request in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: popupTestAccount(),
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                unlockWallets: { _, _ in .canceled }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: 6,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let releaseEvents = await store.events()
        XCTAssertEqual(releaseEvents, ["claim", "abandon"])
        let refreshed = try popupCommand(
            subject: "getApprovalState",
            id: 6,
            requestToken: snapshot.handle.requestToken
        )
        let state = await controller.dispatchJSON(
            request: refreshed,
            profileIdentifier: nil
        )
        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertNotEqual((state["review"] as? [String: Any])?["reviewToken"] as? String, token)
        XCTAssertEqual(state["actions"] as? [String], ["approve", "reject"])
        XCTAssertNil(state["error"])
    }

    func testUnavailableAuthenticationKeepsFeedbackUntilFreshReviewRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 725, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        var authentications = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in
                authentications += 1
                return authentications == 1 ? .unavailable : .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let failed = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(failed["error"] as? String, Strings.somethingWentWrong)
        XCTAssertEqual(failed["actions"] as? [String], ["retry", "reject"])
        XCTAssertNil(failed["review"])

        let stale = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(stale["error"] as? String, Strings.somethingWentWrong)
        XCTAssertEqual(authentications, 1)

        let retried = await controller.dispatchJSON(request: try popupCommand(
            subject: "retryApproval", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        let freshToken = try XCTUnwrap((retried["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertEqual(retried["state"] as? String, "review")
        XCTAssertNil(retried["error"])
        XCTAssertNotEqual(freshToken, token)
        let oldApproval = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(oldApproval["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)

        let cancelled = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: freshToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(cancelled["state"] as? String, "review")
        XCTAssertNotEqual((cancelled["review"] as? [String: Any])?["reviewToken"] as? String, freshToken)
        XCTAssertNil(cancelled["error"])
        XCTAssertEqual(authentications, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "claim", "abandon"])
    }

    func testFailedClaimReleaseDoesNotRestoreActionableReview() async throws {
        for result in [
            ExtensionBridge.StoreMutationResult.retryablePersistenceFailure,
            .ownershipLost,
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 476, provider: .ethereum, method: "signPersonalMessage"), in: store)
            var originalClaim: ExtensionBridge.ApprovalClaim?
            if result == .retryablePersistenceFailure {
                await store.forceNextAbandonResult(result)
            } else {
                await store.observeNextClaim { originalClaim = $0 }
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(
                    unlockWallets: { _, _ in
                        if result == .ownershipLost {
                            do {
                                let claim = try XCTUnwrap(originalClaim)
                                let released = await store.bridge.abandon(claim: claim)
                                XCTAssertEqual(released, .persisted)
                                try await store.holdForeignClaim(handle: snapshot.handle)
                            } catch {
                                XCTFail("Failed to transfer claim ownership: \(error)")
                            }
                        }
                        return .canceled
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
                        XCTFail("A failed release must not sign")
                        return approvedFailureForTesting(.internalError, permit: permit)
                    }) { request in
                        .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage,
                            walletId: "wallet",
                            account: popupTestAccount(),
                            meta: "reviewed",
                            payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approve = try popupCommand(
                subject: "approveRequest",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken,
                reviewToken: token,
                payload: [:]
            )
            _ = await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
            let stateRequest = try popupCommand(
                subject: "getApprovalState",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let state = await controller.dispatchJSON(
                request: stateRequest,
                profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, result == .retryablePersistenceFailure ? "error" : "working")
            XCTAssertNil((state["review"] as? [String: Any])?["reviewToken"])
            XCTAssertEqual(state["actions"] as? [String], result == .retryablePersistenceFailure ? ["retry", "reject"] : [])
            if result == .retryablePersistenceFailure {
                XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
            }
            let repeated = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(repeated["status"] as? String, "ignored")
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
        }
    }

    func testSigningApprovalTakesExecutionDeadlineFromNativeClaim() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let store = try makeStore(clock: { now })
        let snapshot = try await enqueue(popupSnapshot(id: 59, provider: .ethereum, method: "signPersonalMessage"), in: store)
        var capturedDeadline: Date?
        await store.observeNextClaim { capturedDeadline = $0.executionDeadline }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in .canceled }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                },
                clock: { now }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        _ = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(capturedDeadline, now.addingTimeInterval(150))
    }

    func testAuthenticationCancellationDoesNotRestoreUnavailableReviewContext() async throws {
        for unavailable in ["authority", "catalog", "account", "network"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 728, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var currentCatalog: WalletReviewCatalog? = catalog
            var networkAvailable = true
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { currentCatalog }) { _, _ in
                    switch unavailable {
                    case "authority": await store.setAuthorityCurrent(false)
                    case "catalog": currentCatalog = nil
                    case "account":
                        currentCatalog = WalletReviewCatalog(
                            identity: catalog.identity, orderedAccounts: [],
                            knownAccounts: catalog.knownAccounts
                        )
                    case "network": networkAvailable = false
                    default: XCTFail("Unexpected unavailable context")
                    }
                    return .canceled
                },
                loadsTransactionContext: false,
                transactionApprovalOperations: .init(
                    prepare: popupImmediateTransactionOperations().prepare,
                    preflight: { transaction, _ in
                        XCTFail("Canceled authentication must not preflight")
                        return .safe(popupTransactionEstimate())
                    }
                ),
                approvalNetworkResolver: { networkAvailable ? popupApprovalNetwork(chainID: $0) : .unavailable },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("Unavailable review context must not execute")
                    return .rollback
                }) { _ in .approval(popupTransactionAction()) })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
            )
            let result = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(result["state"] as? String, "error", unavailable)
            XCTAssertNil(result["review"], unavailable)
            XCTAssertEqual(result["actions"] as? [String], ["retry", "reject"], unavailable)
            let repeated = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(repeated["status"] as? String, "ignored", unavailable)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"], unavailable)
        }
    }

    func testCallerCancellationDuringAuthenticationReviewRestorationRemainsInterrupted() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 729, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in
                await store.suspendNextAuthorityCheck()
                return .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Caller cancellation must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task { await controller.dispatchJSON(request: approve, profileIdentifier: nil) }
        try await waitForEvent("authorityCheckStarted", store: store)
        task.cancel()
        await store.resumeAuthorityCheck()
        let result = await task.value
        XCTAssertEqual(result["state"] as? String, "error")
        XCTAssertEqual(result["error"] as? String, Strings.approvalInterrupted)
        XCTAssertNil(result["review"])
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "authorityCheckStarted"])
    }

    func testAuthenticationDeadlineReleasesClaimAndInvalidatesSignerRegardlessOfTimerOrder() async throws {
        for timeoutWins in [false, true] {
            let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
            let store = try makeStore(clock: { clock.date })
            let snapshot = try await enqueue(popupSnapshot(
                id: 603, provider: .ethereum, method: "signPersonalMessage"
            ), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let signingAccess = PopupSigningProbe()
            var signer: WalletSigningPreparation!
            let unlockGate = makeGate()
            let timeoutGate = makeGate()
            let cancelled = timeoutWins ? expectation(description: "deadline cancels authentication") : nil
            let finished = expectation(description: "approval releases at deadline")
            let timerReturned = expectation(description: "authentication timer returned")
            var authenticationStarted = false
            var executionCount = 0
            var observedDeadline: Date?
            await store.observeNextClaim { claim in
                clock.setDate(claim.executionDeadline.addingTimeInterval(-0.01))
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { catalog },
                    unlockWallets: { _, authorization in
                        signer = makeWalletSigningPreparationForTesting(
                            scope: authorization,
                            isCurrent: { true },
                            sign: { operation, _ in await signingAccess.sign(operation) },
                            retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                            commit: .vault(acquire: { WalletExecutionLease(release: {}) }),
                            clock: { clock.date }
                        )
                        authenticationStarted = true
                        return await withTaskCancellationHandler {
                            await unlockGate.wait()
                            return .unlocked(catalog: catalog, preparation: signer)
                        } onCancel: {
                            cancelled?.fulfill()
                        }
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { request, _, _, permit in
                        executionCount += 1
                        return approvedFailureForTesting(.internalError, permit: permit)
                    }) { _, _ in
                        .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    },
                    clock: { clock.date },
                    waitForExecutionDeadline: { deadline in
                        observedDeadline = deadline
                        await timeoutGate.wait()
                        if !timeoutWins { XCTAssertTrue(Task.isCancelled) }
                        clock.setDate(deadline)
                        timerReturned.fulfill()
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let request = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
            )
            let approval = Task { @MainActor in
                _ = await controller.dispatchJSON(request: request, profileIdentifier: nil)
                finished.fulfill()
            }
            try await waitForCondition { authenticationStarted && observedDeadline != nil }
            XCTAssertEqual(try XCTUnwrap(observedDeadline).timeIntervalSince(clock.date), 0.01, accuracy: 0.001)
            if timeoutWins {
                timeoutGate.resolve(())
            } else {
                clock.setDate(try XCTUnwrap(observedDeadline))
                unlockGate.resolve(())
            }
            await fulfillment(of: [finished] + [cancelled].compactMap { $0 }, timeout: 1)
            await approval.value
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let retained = try await store.snapshot(handle: snapshot.handle)
            XCTAssertNotEqual(retained.phase, .approving)
            XCTAssertEqual(executionCount, 0)
            XCTAssertTrue(signingAccess.operations.isEmpty)

            unlockGate.resolve(())
            try await waitForCondition { signingAccess.retirementCount > 0 }
            XCTAssertFalse(signer.validateCurrent())
            XCTAssertEqual(executionCount, 0)
            XCTAssertTrue(signingAccess.operations.isEmpty)
            let afterLateResult = await store.events()
            XCTAssertEqual(afterLateResult, events)
            timeoutGate.resolve(())
            await fulfillment(of: [timerReturned], timeout: 1)
        }
    }

    func testReplayOnlyFromAnotherBridgeCancelsPendingPopupAuthentication() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 738, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let replay = try popupReplay(for: snapshot, remainingSeconds: 0)
        let observer = await store.makeObserverBridge()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let gate = makeGate()
        let cancellation = PopupCancellationRecorder()
        let material = PopupSigningProbe()
        var started = false
        var finished = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, scope in
                let preparation = makeWalletSigningPreparationForTesting(
                    scope: scope,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                )
                started = true
                return await withTaskCancellationHandler {
                    await gate.wait()
                    return .unlocked(catalog: catalog, preparation: preparation)
                } onCancel: {
                    cancellation.cancel()
                }
            },
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An expired approval must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished = true
        }
        defer { task.cancel(); gate.resolve(()) }
        try await waitForCondition { started }
        guard case .unavailable = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
            return XCTFail("Replay must wait for the active claim to be released")
        }
        let stopped = await expectEventually(timeout: 5) { cancellation.isCancelled && finished }
        guard stopped else { return }
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        let expired = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(expired.phase, .responded)

        gate.resolve(())
        try await waitForCondition { material.retirementCount == 1 }
        XCTAssertTrue(material.operations.isEmpty)
        let afterLateUnlock = await store.events()
        XCTAssertEqual(afterLateUnlock, events)
    }

    func testShorterReplayDuringPopupAuthenticationExpiresSuspendedPreflight() async throws {
        try await assertPopupPreflightExpires(shortenDuringAuthentication: true)
    }

    func testReplayOnlyFromAnotherBridgeCancelsPendingPopupPreflight() async throws {
        try await assertPopupPreflightExpires(shortenDuringAuthentication: false)
    }

    private func assertPopupPreflightExpires(shortenDuringAuthentication: Bool) async throws {
        let clock = TestClock()
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(id: 739, provider: .ethereum, method: "signTransaction"), in: store)
        let observer = await store.makeObserverBridge()
        let replay = try popupReplay(for: snapshot, remainingSeconds: shortenDuringAuthentication ? 30 : 0)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let material = PopupSigningProbe()
        let authentication = makeGate()
        let preflight = makeGate()
        let cancellation = PopupCancellationRecorder()
        var authenticating = false
        var preflighting = false
        var finished = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, scope in
                authenticating = true
                await authentication.wait()
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: scope,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() },
                    clock: { clock.date }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: .init(prepare: popupImmediateTransactionOperations().prepare) { _, _ in
                preflighting = true
                defer { preflighting = false }
                await withTaskCancellationHandler {
                    await preflight.wait()
                } onCancel: {
                    cancellation.cancel()
                }
                return .safe(popupTransactionEstimate())
            },
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An expired preflight must not execute")
                return .rollback
            }) { _ in .approval(popupTransactionAction()) }, clock: { clock.date })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished = true
        }
        defer {
            task.cancel()
            authentication.resolve(())
            preflight.resolve(())
        }
        try await waitForCondition { authenticating }
        if shortenDuringAuthentication {
            guard case .accepted(let handle, true, _, .replay, _) = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
                return XCTFail("A shorter positive replay must keep the original claim active")
            }
            XCTAssertEqual(handle, snapshot.handle)
            let observed = expectation(description: "Popup reads the shorter window while authenticating")
            await store.transformNextLoad { current in
                XCTAssertEqual(current.phase, .approving)
                XCTAssertLessThanOrEqual(current.pendingWallDeadline ?? .distantFuture, snapshot.createdAt.addingTimeInterval(30))
                observed.fulfill()
                return current
            }
            await fulfillment(of: [observed], timeout: 5)
        }
        authentication.resolve(())
        try await waitForCondition { preflighting }
        XCTAssertEqual(material.retirementCount, 0)
        if shortenDuringAuthentication {
            clock.setDate(snapshot.createdAt.addingTimeInterval(30))
        } else {
            guard case .unavailable = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
                return XCTFail("Replay must wait for the active preflight claim to be released")
            }
        }
        let stopped = await expectEventually(timeout: 5) { cancellation.isCancelled && finished }
        guard stopped else { return }
        XCTAssertTrue(preflighting)
        XCTAssertEqual(material.retirementCount, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        let expired = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(expired.phase, .responded)
        let code = await store.completedErrorCode(handle: snapshot.handle)
        XCTAssertEqual(code, ProviderResponseError.userRejectedCode)
        preflight.resolve(())
        try await waitForCondition { !preflighting }
        XCTAssertTrue(material.operations.isEmpty)
        let afterLatePreflight = await store.events()
        XCTAssertEqual(afterLatePreflight, events)
    }

    func testTaskCancellationDuringAuthenticationDiscardsLateUnlockAndRequiresRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 604, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let gate = makeGate()
        let started = expectation(description: "authentication started")
        let stopped = expectation(description: "authentication task canceled")
        let finished = expectation(description: "approval stopped before late unlock")
        let material = PopupSigningProbe()
        var session: WalletSigningPreparation?
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                let unlocked = makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                )
                session = unlocked
                started.fulfill()
                return await withTaskCancellationHandler {
                    await gate.wait()
                    return .unlocked(catalog: catalog, preparation: unlocked)
                } onCancel: {
                    stopped.fulfill()
                }
            },
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Canceled authentication must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        await fulfillment(of: [stopped, finished], timeout: 1)
        await task.value
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        XCTAssertTrue(material.operations.isEmpty)
        gate.resolve(())
        try await waitForCondition { material.retirementCount == 1 }
        XCTAssertFalse(try XCTUnwrap(session).validateCurrent())
        let afterLateUnlock = await store.events()
        XCTAssertEqual(afterLateUnlock, events)
        let state = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(state["state"] as? String, "error")
        XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
    }

    func testAuthenticationPreflightCatalogExecutionAndLeaseShareOneDeadline() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
        let deadline = clock.date.addingTimeInterval(150)
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 726, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let authenticationGate = makeGate()
        let executionGate = makeGate()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var deadlines = [Date]()
        var cancelledTimers = 0
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var executionStarted = false
        var transaction = popupReadyTransaction()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                await authenticationGate.wait()
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    let source = PopupPreparationSource()
                    transaction = popupPreparedTransaction(incoming)
                    source.yieldPreparedFields(transaction)
                    source.ready()
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()
                    preflightCompletion = source.resolve
                    return try await source.value(cancellation: nil)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                    executionStarted = true
                    await executionGate.wait()
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _ in .approval(popupTransactionAction()) },
                clock: { clock.date },
                waitForExecutionDeadline: { value in
                    deadlines.append(value)
                    do { try await TestDeferred<Void>().value() }
                    catch { cancelledTimers += 1 }
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let request = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
        try await waitForCondition { deadlines.count == 1 }
        clock.setDate(deadline.addingTimeInterval(-50))
        authenticationGate.resolve(())
        try await waitForCondition { deadlines.count == 2 && preflightCompletion != nil }
        clock.setDate(deadline.addingTimeInterval(-5))
        preflightCompletion?(.safe(popupTransactionEstimate()))
        try await waitForCondition { deadlines.count == 6 && executionStarted }
        XCTAssertEqual(deadlines, Array(repeating: deadline, count: 6))
        executionGate.resolve(())
        _ = await task.value
        try await waitForCondition { cancelledTimers == 7 }
        XCTAssertEqual(deadlines, Array(repeating: deadline, count: 7))
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete"])
    }

    func testPreflightWarningAtDeadlineDoesNotRestoreCorrectionReview() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
        let deadline = clock.date.addingTimeInterval(150)
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 727, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let material = PopupSigningProbe()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    let prepared = popupPreparedTransaction(transaction)
                    source.yieldPreparedFields(prepared)
                    source.ready()
                    return source.stream
                },
                preflight: { transaction, _ in
                    let source = PopupPreflightSource()
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    source.resolve(.walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate()))
                    clock.setDate(deadline)
                    return try await source.value(cancellation: nil)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("An expired warning must not execute")
                    return .rollback
                }) { _ in
                    preparations += 1
                    return .approval(popupTransactionAction())
                },
                clock: { clock.date }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let response = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(response["state"] as? String, "error")
        XCTAssertNil(response["review"])
        XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"])
        XCTAssertTrue(material.operations.isEmpty)
        XCTAssertEqual(material.retirementCount, 1)
        let polled = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(polled["state"] as? String, "error")
        XCTAssertNil(polled["review"])
        XCTAssertEqual(preparations, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testSupersededAuthenticationInvalidatesSignerAndPreservesReplacementReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 608, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signingAccess = PopupSigningProbe()
        let unlockGate = makeGate()
        let started = expectation(description: "authentication started")
        var signer: WalletSigningPreparation!
        var originalClaim: ExtensionBridge.ApprovalClaim?
        var preparations = 0
        var executions = 0
        await store.observeNextClaim { originalClaim = $0 }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    signer = makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        isCurrent: { true },
                        sign: { operation, _ in await signingAccess.sign(operation) },
                        retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                        commit: .vault(acquire: { WalletExecutionLease(release: {}) })
                    )
                    started.fulfill()
                    await unlockGate.wait()
                    return .unlocked(catalog: catalog, preparation: signer)
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { request, _, _, permit in
                    executions += 1
                    return approvedFailureForTesting(.internalError, permit: permit)
                }) { _, _ in
                    preparations += 1
                    return .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                }
            )
        )
        let originalToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: originalToken, payload: [:]
        )
        let approval = Task { @MainActor in
            await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        }
        await fulfillment(of: [started], timeout: 1)
        let released = await store.bridge.abandon(claim: try XCTUnwrap(originalClaim))
        XCTAssertEqual(released, .persisted)
        await store.setNativeDeliveryReceipt(.init(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        ), handle: snapshot.handle)
        let read = try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let nativeOwned = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(nativeOwned["state"] as? String, "working")
        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        let replacementToken = try await materializeToken(controller: controller, snapshot: snapshot)
        XCTAssertNotEqual(replacementToken, originalToken)
        XCTAssertEqual(preparations, 2)

        unlockGate.resolve(())
        _ = await approval.value
        XCTAssertFalse(signer.validateCurrent())
        XCTAssertGreaterThan(signingAccess.retirementCount, 0)
        XCTAssertTrue(signingAccess.operations.isEmpty)
        XCTAssertEqual(executions, 0)
        let current = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(current["state"] as? String, "review")
        XCTAssertEqual(current["actions"] as? [String], ["approve", "reject"])
        XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, replacementToken)
        XCTAssertNil(current["error"])
        XCTAssertEqual(preparations, 2)
    }

    private func popupReplay(for snapshot: ExtensionBridge.Snapshot, remainingSeconds: Int) throws -> ExtensionBridge.Ingress {
        let request = try XCTUnwrap(snapshot.request)
        var raw = popupRequestObject(request)
        raw["admissionDeadline"] = request.admissionDeadlineMilliseconds
        raw["authority"] = request.authority?.json
        raw["approvalWindow"] = [
            "deadline": Int(snapshot.createdAt.timeIntervalSince1970 * 1_000) + remainingSeconds * 1_000,
            "remaining": remainingSeconds * 1_000,
        ]
        if remainingSeconds == 0 { raw["replayOnly"] = true }
        guard case .accepted(let replay) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner,
            receivedAt: .init(clock: { snapshot.createdAt })
        ) else { throw CocoaError(.coderInvalidValue) }
        return replay
    }
}

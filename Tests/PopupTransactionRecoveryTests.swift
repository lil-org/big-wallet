import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupTransactionRecoveryTests: XCTestCase, PopupTestSupport {
    func testTransactionRematerializesAfterRetryableExecutionStartFailure() async throws {
        try await verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: false)
    }

    func testExpiredPreflightAfterSigningAccessValidationReopensReviewWithoutConsent() async throws {
        try await verifyExpiredPreflightRefresh(expiresDuringAuthorization: false)
    }

    func testExpiredPreflightDuringAuthorizationExplainsTheRefreshedReview() async throws {
        try await verifyExpiredPreflightRefresh(expiresDuringAuthorization: true)
    }

    private func verifyExpiredPreflightRefresh(expiresDuringAuthorization: Bool) async throws {
        let clock = TestClock()
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 36, provider: .ethereum, method: "signTransaction"), in: store)
        if expiresDuringAuthorization { await store.failNextAuthorization(with: .preflightExpired) }
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signing = PopupSigningProbe()
        let consents = LockedTestValue(0)
        var authentications = 0
        var preflights = 0
        var broadcasts = 0
        var validatedAfterFirstPreflight = false
        let controller = makePopupSessionsForTesting(store: store,
            walletEnvironment: PopupWalletEnvironment(reviewCatalog: { catalog }, approvalCatalog: {
                if preflights == 1 && !validatedAfterFirstPreflight {
                    validatedAfterFirstPreflight = true
                    if !expiresDuringAuthorization { clock.advanceUptime(by: 31_000_000_000) }
                }
                return catalog
            }, unlockWallets: { _, scope in
                authentications += 1
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: scope,
                    sign: { operation, _ in await signing.sign(operation) },
                    retireSigningMaterial: { signing.retireSigningMaterial() }))
            }), loadsTransactionContext: false,
            transactionApprovalOperations: .init(prepare: popupImmediateTransactionOperations().prepare, preflight: { _, _ in
                preflights += 1
                return .safe(popupTransactionEstimate(), observedAt: clock.instant)
            }), approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                await popupPreparedBroadcast(permit: permit, signer: signer)
            }) { _ in .approval(popupTransactionAction()) }, broadcaster: PopupBroadcastSender { _, _ in
                broadcasts += 1
                return .notSubmitted(.ethereum(.rpc(.notSubmitted)))
            }, hooks: .init(checkpoint: { _, _ in }, event: { event in
                if event.kind == .consentAccepted { consents.increment() }
            }), monotonicClock: { clock.instant }))

        func approve(_ token: String) async throws -> WireProtocol.JSONObject {
            let request = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
            return try await controller.dispatchPreparedJSON(request: request, profileIdentifier: nil)
        }
        let firstToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let refreshed = try await approve(firstToken)
        let review = try XCTUnwrap(refreshed["review"] as? [String: Any])
        let secondToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertTrue(validatedAfterFirstPreflight)
        XCTAssertEqual(refreshed["state"] as? String, "review")
        XCTAssertEqual(refreshed["error"] as? String, Strings.preflightExpired)
        XCTAssertTrue((refreshed["actions"] as? [String])?.contains("approve") == true)
        XCTAssertNotEqual(firstToken, secondToken)
        XCTAssertEqual(consents.value, expiresDuringAuthorization ? 1 : 0)
        XCTAssertTrue(signing.operations.isEmpty)
        XCTAssertGreaterThan(signing.retirementCount, 0)
        XCTAssertEqual(broadcasts, 0)
        let unrelated = try await enqueue(popupSnapshot(id: 37, profileIdentifier: UUID(), provider: .ethereum,
            method: "signTransaction"), in: store)
        let other = try await controller.dispatchPreparedJSON(request: try popupCommand(subject: "getApprovalState",
            id: unrelated.handle.id, requestToken: unrelated.handle.requestToken), profileIdentifier: unrelated.handle.profileIdentifier)
        XCTAssertEqual(other["state"] as? String, "review")
        XCTAssertNil(other["error"])
        let stale = try await approve(firstToken)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)
        let completed = try await approve(secondToken)
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["error"])
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(preflights, 2)
        XCTAssertEqual(consents.value, expiresDuringAuthorization ? 2 : 1)
        XCTAssertEqual(signing.operations.count, 1)
        XCTAssertEqual(broadcasts, 1)
    }

    func testNonceConflictExplainsTheRetryBeforeOfferingAFreshReview() async throws {
        try await verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: true)
    }

    private func verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: Bool) async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 36, provider: .ethereum, method: "signTransaction"), in: store)
        await store.failNextAuthorization(with: nonceConflict ? .nonceConflict : .retryablePersistenceFailure)
        let transaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        var resolveCount = 0
        var authentications = 0
        let pendingNonce = LockedTestValue("0x1")
        var forcedGasChecks = [Bool]()
        let operations = TransactionApprovalOperations(
            prepare: { transaction, forceGasCheck, _ in
                let source = PopupPreparationSource()
                forcedGasChecks.append(forceGasCheck)
                if transaction.nonce == nil { source.yield(.nonce(pendingNonce.value)) }
                source.yield(.gasLimit("0x5208"))
                source.yield(.resolvedFee(.init(preparedFee: .legacy(gasPrice: 10), provenance: .init(gasPrice: .dapp))))
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            let transaction = popupExecutedTransaction(approval: approval)
            XCTAssertEqual(transaction?.decimalNonceString, nonceConflict ? "9" : "8")
            XCTAssertEqual(transaction?.nonceIsAutomatic, !nonceConflict)
            resolveCount += 1
            await store.record("resolve")
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: network,
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authentications += 1
                    if nonceConflict && authentications == 2 { return .canceled }
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        var firstToken = try await materializeToken(controller: controller, snapshot: snapshot)
        if nonceConflict {
            let edit = try popupCommand(subject: "applyTransactionEdits", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: firstToken,
                payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.00000001"])
            let edited = try await controller.dispatchPreparedJSON(request: edit, profileIdentifier: nil)
            XCTAssertEqual(edited["status"] as? String, "ok")
            firstToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        }
        let firstApproval = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: firstToken,
            payload: [:]
        )

        let firstResponse = await controller.dispatchJSON(
            request: firstApproval,
            profileIdentifier: nil
        )
        XCTAssertEqual(firstResponse["status"] as? String, "ok")
        let firstEvents = await store.events()
        XCTAssertEqual(firstEvents, ["claim", nonceConflict ? "returnToReview" : "abandon"])
        XCTAssertEqual(resolveCount, 0)

        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let stopped = await controller.dispatchJSON(request: stateRequest, profileIdentifier: nil)
        XCTAssertEqual(stopped["state"] as? String, "error")
        XCTAssertNil(stopped["review"])
        if nonceConflict {
            XCTAssertEqual(firstResponse["error"] as? String, Strings.nonceConflict)
            XCTAssertEqual(stopped["error"] as? String, Strings.nonceConflict)
            XCTAssertEqual(stopped["actions"] as? [String], ["retry", "reject"])
        }
        pendingNonce.value = "0x8"
        let state = try await retryApproval(controller: controller, snapshot: snapshot)
        let review = try XCTUnwrap(state["review"] as? [String: Any])
        var secondToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertEqual((review["editor"] as? [String: Any])?["nonce"] as? String, nonceConflict ? "7" : "8")
        XCTAssertEqual(review["manualNonce"] as? String, nonceConflict ? "7" : nil)
        XCTAssertEqual(forcedGasChecks.last, nonceConflict)
        let stale = await controller.dispatchJSON(request: firstApproval, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)
        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertTrue((state["actions"] as? [String])?.contains("approve") == true)
        XCTAssertNotEqual(secondToken, firstToken)

        if nonceConflict {
            let edit = try popupCommand(subject: "applyTransactionEdits", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: secondToken,
                payload: ["mode": "custom", "nonce": "9", "gasPriceGwei": "0.00000001"])
            let edited = try await controller.dispatchPreparedJSON(request: edit, profileIdentifier: nil)
            let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
            let approve = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: editedToken, payload: [:])
            let cancelled = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            let retained = try XCTUnwrap(cancelled["review"] as? [String: Any])
            XCTAssertEqual(retained["manualNonce"] as? String, "9")
            secondToken = try XCTUnwrap(retained["reviewToken"] as? String)
            XCTAssertNotEqual(secondToken, editedToken)
            let pending = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(pending.requestBinding?.replacementNonce?.nonce, "0x7")
        }

        let secondApproval = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: secondToken,
            payload: [:]
        )
        let secondResponse = await controller.dispatchJSON(
            request: secondApproval,
            profileIdentifier: nil
        )

        XCTAssertEqual(secondResponse["status"] as? String, "ok")
        XCTAssertEqual(resolveCount, 1)
        XCTAssertEqual(authentications, nonceConflict ? 3 : 2)
        let secondEvents = await store.events()
        XCTAssertEqual(
            secondEvents,
            firstEvents + (nonceConflict ? ["claim", "abandon"] : []) + ["claim", "resolve", "complete"]
        )
    }

    func testTransactionPresentationChangeWhileClaimingRequiresRetry() async throws {
        for result in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
            try await assertTransactionPresentationChangeReturnsToReview(duringAuthorityCheck: false, releaseResult: result)
        }
    }

    func testTransactionPresentationChangeWhileCheckingAuthorityReturnsToReview() async throws {
        try await assertTransactionPresentationChangeReturnsToReview(duringAuthorityCheck: true)
    }

    private func assertTransactionPresentationChangeReturnsToReview(
        duringAuthorityCheck: Bool,
        releaseResult: ExtensionBridge.StoreMutationResult = .persisted
    ) async throws {
        let store = try makeStore()
        if releaseResult != .persisted { await store.forceNextAbandonResult(releaseResult) }
        let snapshot = try await enqueue(popupSnapshot(id: 35, provider: .ethereum, method: "signTransaction"), in: store)
        if duringAuthorityCheck {
            await store.suspendNextAuthorityCheck()
        } else {
            await store.suspendNextClaim()
        }
        var transaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        var preparationUpdate: ((TransactionDraft) -> Void)?
        var authenticationCount = 0
        var preflightCount = 0
        var resolveCount = 0
        let operations = TransactionApprovalOperations(
            prepare: { incoming, _, _ in
                let source = PopupPreparationSource()
                transaction = popupPreparedTransaction(incoming)
                preparationUpdate = source.yieldPreparedFields
                source.yieldPreparedFields(transaction)
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                preflightCount += 1
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: network,
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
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
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let dispatch = Task { @MainActor in
            await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
        }

        try await waitForEvent(duringAuthorityCheck ? "authorityCheckStarted" : "claimStarted", store: store)
        var lateTransaction = transaction
        lateTransaction.interpretation = "Late interpretation"
        preparationUpdate?(lateTransaction)
        var observedUpdate = true
        if duringAuthorityCheck {
            observedUpdate = await expectEventually {
                let state = await controller.dispatchJSON(request: stateRequest, profileIdentifier: nil)
                guard let review = state["review"] as? [String: Any],
                      let currentToken = review["reviewToken"] as? String else { return false }
                return review["dataInterpretation"] as? String == "Late interpretation" && currentToken != token
            }
            await store.resumeAuthorityCheck()
        } else {
            await store.resumeClaim()
        }

        let response = await dispatch.value
        guard observedUpdate else { throw PopupRequestSessionsTestError.timedOut }
        let events = await store.events()
        let state = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["status"] as? String, "ignored")
        XCTAssertEqual(events, duringAuthorityCheck ? ["authorityCheckStarted"] : ["claimStarted", "claim", "abandon"])
        XCTAssertEqual(state["state"] as? String, duringAuthorityCheck ? "review" : "error")
        if releaseResult == .retryablePersistenceFailure {
            XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
        }
        XCTAssertEqual(
            (state["review"] as? [String: Any])?["dataInterpretation"] as? String,
            duringAuthorityCheck ? "Late interpretation" : nil
        )
        if duringAuthorityCheck {
            let updatedToken = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(updatedToken, token)
        } else {
            XCTAssertNil(state["review"])
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
            let retried = try await retryApproval(controller: controller, snapshot: snapshot)
            let freshToken = try XCTUnwrap((retried["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(freshToken, token)
        }
        let staleApproval = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(staleApproval["status"] as? String, "ignored")
        XCTAssertEqual(authenticationCount, 0)
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(resolveCount, 0)
    }

    func testCompletedRequestPollingSettlesPendingTransactionPreflight() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 64, provider: .ethereum, method: "signTransaction"), in: store)
        var activeClaim: ExtensionBridge.ApprovalClaim?
        await store.observeNextClaim { activeClaim = $0 }
        var transaction = popupReadyTransaction()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var access: WalletSigningPreparation!
        let cancellation = PopupCancellationRecorder()
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var dispatchCompleted = false
        var executionCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    access = makeWalletSigningPreparationForTesting(scope: authorization)
                    return .unlocked(catalog: catalog, preparation: access)
                }
            ),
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
                    return try await source.value(cancellation: cancellation)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, _, permit in
                    executionCount += 1
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _ in
                    .approval(.approveTransaction(SendTransactionAction(
                        transaction: transaction,
                        resolvedNetwork: ResolvedEthereumNetwork(
                            network: popupTransactionNetwork(),
                            source: .custom
                        ),
                        walletId: "wallet",
                        account: popupTestAccount()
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
        let dispatch = Task { @MainActor in
            let result = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            dispatchCompleted = true
            return result
        }
        try await waitForCondition { preflightCompletion != nil }
        _ = try XCTUnwrap(snapshot.request)
        let released = await store.bridge.abandon(claim: try XCTUnwrap(activeClaim))
        XCTAssertEqual(released, .persisted)
        _ = await store.completeImmediate(
            handle: snapshot.handle, expectedBinding: snapshot.requestBinding, resolution: .failure(.userRejected)
        )
        let pending = try popupCommand(subject: "getPendingRequests", id: 99)

        _ = await controller.dispatchJSON(request: pending, profileIdentifier: nil)
        try await waitForCondition { dispatchCompleted }
        let response = await dispatch.value

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertTrue(cancellation.isCancelled)
        XCTAssertFalse(access.validateCurrent())
        preflightCompletion?(.safe(popupTransactionEstimate()))
        XCTAssertEqual(executionCount, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete", "abandon"])
    }

    func testTransactionPreflightDeadlineReleasesClaimAndIgnoresLateResults() async throws {
        for remainingAfterAuthentication in [0.05, 0] {
            let deadline = Date(timeIntervalSince1970: 1_900_000_000)
            let nativeClock = TestClock(date: deadline.addingTimeInterval(-150))
            let store = try makeStore(clock: { nativeClock.date })
            let snapshot = try await enqueue(popupSnapshot(id: 65, provider: .ethereum, method: "signTransaction"), in: store)
            var transaction = popupReadyTransaction()
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var access: WalletSigningPreparation!
            let cancellation = PopupCancellationRecorder()
            let deadlineGate = makeGate()
            var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
            var dispatchCompleted = false
            var executionCount = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { catalog },
                    unlockWallets: { _, authorization in
                        access = makeWalletSigningPreparationForTesting(scope: authorization)
                        nativeClock.setDate(deadline.addingTimeInterval(-remainingAfterAuthentication))
                        return .unlocked(catalog: catalog, preparation: access)
                    }
                ),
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
                        return try await source.value(cancellation: cancellation)
                    }
                ),
                approvalNetworkResolver: popupApprovalNetwork,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, _, permit in
                        executionCount += 1
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }) { _ in
                        .approval(.approveTransaction(SendTransactionAction(
                            transaction: transaction,
                            resolvedNetwork: ResolvedEthereumNetwork(
                                network: popupTransactionNetwork(), source: .custom
                            ),
                            walletId: "wallet", account: popupTestAccount()
                        )))
                    },
                    clock: { nativeClock.date },
                    waitForExecutionDeadline: { deadline in
                        await deadlineGate.wait()
                        guard !Task.isCancelled else { return }
                        nativeClock.setDate(deadline)
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: [:]
            )
            let dispatch = Task { @MainActor in
                let response = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
                dispatchCompleted = true
                return response
            }
            defer {
                deadlineGate.resolve(())
                preflightCompletion?(.unavailable(popupTransactionEstimate()))
            }

            if remainingAfterAuthentication > 0 {
                try await waitForCondition { preflightCompletion != nil }
                XCTAssertFalse(dispatchCompleted)
                deadlineGate.resolve(())
            }
            try await waitForCondition { dispatchCompleted }
            let response = await dispatch.value

            XCTAssertEqual(response["state"] as? String, "error")
            XCTAssertNil(response["review"])
            XCTAssertFalse(access.validateCurrent())
            XCTAssertEqual(preflightCompletion != nil, remainingAfterAuthentication > 0)
            if preflightCompletion != nil { XCTAssertTrue(cancellation.isCancelled) }
            preflightCompletion?(.safe(popupTransactionEstimate()))
            XCTAssertEqual(executionCount, 0)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let stored = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(stored.phase, .queued)
        }
    }

    func testTransactionNoticeReleasesClaimAndRetryRequiresCurrentReview() async throws {
        for releaseResult in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
            let store = try makeStore()
            if releaseResult != .persisted { await store.forceNextAbandonResult(releaseResult) }
            let snapshot = try await enqueue(popupSnapshot(id: 34, provider: .ethereum, method: "signTransaction"), in: store)
            var transaction = popupReadyTransaction()
            let network = popupTransactionNetwork()
            var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
            var preparationCount = 0
            var preflightCount = 0
            var unlockCount = 0
            let incomplete = GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 10)
            let operations = TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    preparationCount += 1
                    let source = PopupPreparationSource()
                    transaction = popupPreparedTransaction(incoming)
                    source.yieldPreparedFields(transaction)
                    if preparationCount == 2 { source.estimate(incomplete) }
                    if preparationCount == 3 { source.estimate(popupTransactionEstimate()) }
                    source.ready()
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()
                    preflightCount += 1
                    preflightCompletion = source.resolve
                    return try await source.value(cancellation: nil)
                }
            )
            let processor = CompactPopupProcessor { request in
                .approval(.approveTransaction(SendTransactionAction(
                    transaction: transaction,
                    resolvedNetwork: ResolvedEthereumNetwork(
                        network: network,
                        source: .custom
                    ),
                    walletId: "wallet",
                    account: popupTestAccount()
                )))
            }
            let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
            let owned = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
            var access: WalletSigningPreparation!
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(
                    reviewCatalog: { authenticationCatalog },
                    unlockWallets: { _, authorization in
                        unlockCount += 1
                        access = makeWalletSigningPreparationForTesting(
                            scope: authorization,
                            isCurrent: { true },
                            sign: { operation, _ in await owned.sign(operation) },
                            retireSigningMaterial: { owned.retireSigningMaterial() },
                            commit: .vault(acquire: { WalletExecutionLease(release: {}) })
                        )
                        return .unlocked(catalog: authenticationCatalog, preparation: access)
                    }
                ),
                loadsTransactionContext: false,
                transactionApprovalOperations: operations,
                approvalNetworkResolver: popupApprovalNetwork,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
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
            let dispatch = Task { @MainActor in
                await controller.dispatchJSON(
                    request: approve,
                    profileIdentifier: nil
                )
            }

            try await waitForCondition { preflightCompletion != nil }
            preflightCompletion?(.unavailable(incomplete))
            let response = await dispatch.value
            let events = await store.events()
            XCTAssertEqual(response["status"] as? String, "ok")
            XCTAssertEqual(events, ["claim", "abandon"])
            XCTAssertEqual(owned.retirementCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            if releaseResult != .persisted {
                XCTAssertEqual(response["state"] as? String, "error")
                XCTAssertNil(response["review"])
                XCTAssertEqual(response["error"] as? String, releaseResult == .retryablePersistenceFailure ? Strings.failedToLoad : Strings.approvalInterrupted)
                continue
            }
            XCTAssertEqual(response["state"] as? String, "review")
            XCTAssertNotNil((response["review"] as? [String: Any])?["notice"])

            let stateRequest = try popupCommand(
                subject: "getApprovalState",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let state = await controller.dispatchJSON(
                request: stateRequest,
                profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "review")
            XCTAssertNotNil((state["review"] as? [String: Any])?["notice"])
            XCTAssertTrue((state["actions"] as? [String])?.contains("retryTransaction") == true)
            XCTAssertFalse((state["actions"] as? [String])?.contains("approve") == true)
            let reviewToken = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(reviewToken, token)

            let stale = await controller.dispatchJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token
            ), profileIdentifier: nil)
            XCTAssertEqual(stale["status"] as? String, "ignored")
            XCTAssertEqual(preparationCount, 1)

            let stillUnavailable = try await controller.dispatchPreparedJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: reviewToken
            ), profileIdentifier: nil)
            XCTAssertEqual(preparationCount, 2)
            XCTAssertEqual(stillUnavailable["status"] as? String, "ok")
            let actions = try XCTUnwrap(stillUnavailable["actions"] as? [String])
            XCTAssertTrue(actions.contains("retryTransaction"))
            XCTAssertFalse(actions.contains("approve"))
            XCTAssertTrue(actions.contains("editTransaction"))
            let review = try XCTUnwrap(stillUnavailable["review"] as? [String: Any])
            XCTAssertNotNil(review["notice"])
            let currentToken = try XCTUnwrap(review["reviewToken"] as? String)
            let prematureApproval = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: currentToken, payload: [:]
            ), profileIdentifier: nil)
            XCTAssertEqual(prematureApproval["status"] as? String, "ignored")
            XCTAssertEqual(unlockCount, 1)
            XCTAssertEqual(preflightCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            let retried = try await controller.dispatchPreparedJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: currentToken
            ), profileIdentifier: nil)
            XCTAssertEqual(retried["status"] as? String, "ok")
            XCTAssertEqual(preparationCount, 3)
            XCTAssertTrue((retried["actions"] as? [String])?.contains("approve") == true)
            XCTAssertNil((retried["review"] as? [String: Any])?["notice"])
            XCTAssertEqual(unlockCount, 1)
            XCTAssertEqual(preflightCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            XCTAssertEqual(owned.retirementCount, 1)
            let eventsAfterRetry = await store.events()
            XCTAssertEqual(eventsAfterRetry, ["claim", "abandon"])
        }
    }

    func testHungBroadcastTimesOutToRecoveryAndInvokesSendOnce() async throws {
        for rejected in [false, true] {
            try await verifyLateBroadcastSettlement(rejected: rejected)
        }
    }

    private func verifyLateBroadcastSettlement(rejected: Bool) async throws {
        let store = try makeStore()
        let started = makeGate()
        let finishRPC = makeGate()
        let snapshot = try await enqueue(popupSnapshot(id: 8, provider: .ethereum, method: "signTransaction"), in: store)
        let hash = try popupTransactionHashForTesting()
        let sender = PopupBroadcastSender { signed, _ in
            XCTAssertEqual(EthereumSigner.transactionHash(signedTransaction: signed), hash)
            await store.record("send")
            started.resolve(())
            await finishRPC.wait()
            return rejected ? .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled)))) : .accepted(hash)
        }
        let processor = CompactPopupProcessor(execute: { _, _, signer, permit in
            await popupPreparedBroadcast(permit: permit, signer: signer)
        }) { _ in .approval(popupTransactionAction()) }
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, scope in .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: scope)) }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor, broadcaster: sender,
                waitForBroadcastTimeout: { _ in await started.wait() })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let recovered = expectation(description: "Recovery completes while the RPC is still pending")
        let approval = Task { @MainActor in
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            recovered.fulfill()
        }
        await fulfillment(of: [recovered], timeout: 2)
        let response = await store.response(handle: snapshot.handle)
        let original = try XCTUnwrap(response)
        let checkpointCommitted = await store.checkpointApprovalWasCommitted(handle: snapshot.handle)
        XCTAssertTrue(checkpointCommitted)
        XCTAssertEqual(original["approvalCommitted"] as? Bool, true)
        let error = try XCTUnwrap(original["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual((error["data"] as? [String: Any])?["transactionHash"] as? String, hash)
        guard case .uncertain(hash)? = store.nonceOutcome(for: snapshot.handle) else { return XCTFail("Expected an uncertain checkpoint") }

        finishRPC.resolve(())
        await approval.value
        try await waitForCondition {
            switch (store.nonceOutcome(for: snapshot.handle), rejected) {
            case (.accepted(let settled)?, false), (.rejected(let settled, _)?, true): settled == hash
            default: false
            }
        }
        let finalResponse = await store.response(handle: snapshot.handle)
        XCTAssertEqual(finalResponse as NSDictionary?, original as NSDictionary)
        let events = await store.events()
        XCTAssertEqual(events.filter { $0 == "send" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "complete" }.count, 1)

        let next = try await makeExecutionSetup(store: store, id: 9, automaticNonce: "0x0")
        defer { next.claim.releaseUnapproved() }
        XCTAssertTrue(next.claim.adoptForExecution())
        switch (await store.authorize(claim: next.claim, approval: next.approval), rejected) {
        case (.authorized(let permit), true): permit.releaseLease()
        case (.nonceConflict, false): break
        default: XCTFail("Only a definitive rejection should release the nonce for another automatic transfer")
        }
    }
}

private func popupTransactionHashForTesting() throws -> String {
    let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
    let network = ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom)
    let checked = try XCTUnwrap(preflightedTransactionForTesting(popupReadyTransaction(), reviewedNetwork: network,
        approvedAccount: .init(walletID: "wallet", account: popupTestAccount())))
    let signed = try EthereumSigner.signedTransaction(transaction: checked, privateKey: key, network: network).get()
    return try XCTUnwrap(EthereumSigner.transactionHash(signedTransaction: signed))
}

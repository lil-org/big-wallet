import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
// ∅ 2026 lil org

import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupRequestSessionsTests: XCTestCase, PopupTestSupport {
    func testSessionUsesFourDisposablePhasesAndOneReviewToken() throws {
        let session = try makeSession()
        let initialToken = session.reviewToken

        let token = try XCTUnwrap(session.beginApproval())
        guard case .working = session.publicPresentation else { return XCTFail("Expected claiming presentation") }
        XCTAssertNotEqual(token, initialToken)

        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertFalse(session.beginAuthentication(token: token))
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertTrue(session.hasActiveClaim)
        XCTAssertTrue(session.beginAuthentication(token: token))
        guard case .authenticating = session.publicPresentation else { return XCTFail("Expected authentication presentation") }
        XCTAssertTrue(session.finishAuthentication(token: token))
        guard case .working = session.publicPresentation else { return XCTFail("Expected working presentation") }
        XCTAssertTrue(session.returnToReview(token: token))
        guard case .review(let review) = session.publicPresentation else { return XCTFail("Expected review presentation") }
        XCTAssertEqual(review.reviewToken, session.reviewToken)
        XCTAssertFalse(session.hasActiveClaim)

        session.fail(.failedToLoad)
        guard case .error(let message, let actions) = session.publicPresentation else { return XCTFail("Expected error presentation") }
        XCTAssertEqual(message, .failedToLoad)
        XCTAssertEqual(actions, [.retry, .reject])
    }

    func testStaleReviewTokenCannotMutateSession() throws {
        let session = try makeSession()
        let token = try XCTUnwrap(session.beginApproval())
        let stale = UUID()

        XCTAssertFalse(session.acceptClaim(token: stale))
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertFalse(session.beginAuthentication(token: stale))
        session.fail(.approvalInterrupted, token: stale)
        guard case .working = session.publicPresentation else { return XCTFail("Stale actions changed the presentation") }
    }

    func testMaterialReviewChangesRotateTheSingleReviewToken() throws {
        let session = try makeSession()
        let first = session.reviewToken
        let firstRevision = session.presentationRevision
        session.rotateReviewToken()
        XCTAssertNotEqual(session.reviewToken, first)
        XCTAssertEqual(session.presentationRevision, firstRevision + 1)

        let active = try XCTUnwrap(session.beginApproval())
        session.rotateReviewToken()
        XCTAssertEqual(session.reviewToken, active)
        XCTAssertEqual(session.presentationRevision, firstRevision + 2)
    }

    func testSessionPreservesFeedbackAcrossAuthentication() throws {
        let session = try makeSession()
        session.setFeedback(.addAccountToConnect)
        XCTAssertEqual(session.feedback, .addAccountToConnect)
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertNil(session.feedback)
        XCTAssertTrue(session.acceptClaim(token: token))
        session.setFeedback(.approvalInterrupted)
        XCTAssertTrue(session.beginAuthentication(token: token))
        XCTAssertEqual(session.feedback, .approvalInterrupted)
        XCTAssertTrue(session.finishAuthentication(token: token))
        XCTAssertTrue(session.returnToReview(token: token))
        XCTAssertEqual(session.feedback, .approvalInterrupted)
        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertNotEqual(session.reviewToken, token)
        XCTAssertFalse(session.returnToReview(token: token))
    }

    func testSessionCanReturnToReviewFromUnclaimedAndFailedAttempts() throws {
        let session = try makeSession()
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertTrue(session.returnToReview(token: token))
        guard case .review = session.publicPresentation else { return XCTFail("Expected review after abandoning claim") }
        let freshToken = session.reviewToken
        XCTAssertNotEqual(freshToken, token)
        session.fail(.failedToLoad, token: token)
        guard case .review = session.publicPresentation else { return XCTFail("Stale failure replaced the review") }
        XCTAssertFalse(session.returnToReview(token: token))
        session.fail(.failedToLoad, token: freshToken)
        XCTAssertTrue(session.returnToReview(token: freshToken))
        XCTAssertEqual(session.feedback, .failedToLoad)
        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertNotEqual(session.reviewToken, freshToken)
    }

    func testReservedRejectionAndQueueRepliesNeverPrepareAReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 700, provider: .ethereum, method: "signTransaction"), in: store)
        var catalogReads = 0
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                catalogReads += 1
                return WalletReviewCatalog(account: popupTestAccount())
            }, unlockWallets: { _, _ in
                XCTFail("Reserved replies must not authenticate")
                return .canceled
            }),
            loadsTransactionContext: false,
            transactionApprovalOperations: unusedPopupTransactionOperations(),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(popupTransactionAction())
            })
        )
        let queue = await controller.dispatchJSON(
            request: try popupCommand(subject: "getPendingRequests", id: 699), profileIdentifier: nil
        )
        XCTAssertEqual(queue["pendingCount"] as? Int, 1)
        await store.forceNextRejectResult(.ownershipLost)
        let reply = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(reply["status"] as? String, "ignored")
        XCTAssertEqual(reply["state"] as? String, "working")
        XCTAssertEqual(catalogReads, 0)
        XCTAssertEqual(preparations, 0)
    }

    func testCommandRepliesCarryCurrentStateWithoutAnotherRead() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 701, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let stale = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased(),
            payload: [:]
        )
        let ignored = popupResponseJSON(await controller.dispatch(request: stale, profileIdentifier: nil))
        XCTAssertEqual(Set(ignored.keys), ["status", "approval"])
        XCTAssertEqual(ignored["status"] as? String, "ignored")
        let current = try XCTUnwrap(ignored["approval"] as? [String: Any])
        XCTAssertEqual(current["state"] as? String, "review")
        XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, token)
        let reject = try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let completed = popupResponseJSON(await controller.dispatch(request: reject, profileIdentifier: nil))
        XCTAssertEqual(completed["status"] as? String, "ok")
        XCTAssertEqual((completed["approval"] as? [String: Any])?["state"] as? String, "missing")
        let pending = await controller.dispatchJSON(
            request: try popupCommand(subject: "getPendingRequests", id: 702),
            profileIdentifier: nil
        )
        XCTAssertEqual((pending["completedResponses"] as? [[String: Any]])?.count, 1)
    }

    func testTransactionTokenRotationDuringCatalogReadReturnsCurrentReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 709, provider: .ethereum, method: "signTransaction"), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let action = SendTransactionAction(
            transaction: popupReadyTransaction(),
            resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
            walletId: "wallet", account: popupTestAccount()
        )
        let source = PopupPreparationSource()
        var preparationInput: TransactionDraft?
        var preparations = 0
        let catalogStarted = expectation(description: "Cached catalog read started")
        let catalogGate = makeGate()
        defer { catalogGate.resolve(()) }
        var suspendCatalog = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if suspendCatalog {
                    suspendCatalog = false
                    catalogStarted.fulfill()
                    await catalogGate.wait()
                }
                return catalog
            }),
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    preparationInput = incoming
                    return source.stream
                },
                preflight: { transaction, _ in
                    XCTFail("A stale approval must not preflight")
                    return .unavailable(.init(info: nil, nextBaseFee: nil))
                }
            ),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(.approveTransaction(action))
            })
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken)
        let initial = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        let initialToken = try XCTUnwrap((initial["review"] as? [String: Any])?["reviewToken"] as? String)
        suspendCatalog = true
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        defer { pending.cancel() }
        await fulfillment(of: [catalogStarted], timeout: 2)

        let prepared = popupPreparedTransaction(try XCTUnwrap(preparationInput))
        source.yieldPreparedFields(prepared)
        source.ready()
        let updated = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let updatedToken = try XCTUnwrap((updated["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertNotEqual(updatedToken, initialToken)
        catalogGate.resolve(())

        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "review")
        XCTAssertEqual((completed["review"] as? [String: Any])?["reviewToken"] as? String, updatedToken)
        XCTAssertEqual((completed["review"] as? [String: Any])?["canBackOffRefresh"] as? Bool, true)
        XCTAssertEqual(preparations, 1)
        let staleApproval = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: initialToken, payload: [:])
        let ignored = await controller.dispatchJSON(request: staleApproval, profileIdentifier: nil)
        XCTAssertEqual(ignored["status"] as? String, "ignored")
        XCTAssertEqual((ignored["review"] as? [String: Any])?["reviewToken"] as? String, updatedToken)
    }

    func testRejectedRequestCannotReappearAfterSuspendedPreparation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 706, provider: .ethereum), in: store)
        let started = expectation(description: "Preparation started")
        let gate = makeGate()
        let processor = PreparationRecordingDappRequestProcessor()
        processor.beforePreparation = {
            started.fulfill()
            await gate.wait()
        }
        let controller = makePopupSessionsForTesting(
            store: store, walletEnvironment: popupWalletEnvironment(), loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [started], timeout: 2)
        let rejected = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(rejected["state"] as? String, "missing")
        gate.resolve(())
        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["review"])
    }

    func testRejectedRequestCannotReappearAfterSuspendedCatalogValidation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 707, provider: .ethereum), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let started = expectation(description: "Catalog validation started")
        let gate = makeGate()
        var catalogReads = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                catalogReads += 1
                if catalogReads == 2 {
                    started.fulfill()
                    await gate.wait()
                }
                return catalog
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: PreparationRecordingDappRequestProcessor())
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [started], timeout: 2)
        let rejected = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(rejected["state"] as? String, "missing")
        gate.resolve(())
        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["review"])
    }

    func testLateCatalogFailureCannotDiscardAuthenticatingSession() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 708, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let catalogStarted = expectation(description: "Cached catalog validation started")
        let authenticationStarted = expectation(description: "Authentication started")
        let catalogGate = makeGate()
        let authenticationGate = makeGate()
        var suspendCatalog = false
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if suspendCatalog {
                    suspendCatalog = false
                    catalogStarted.fulfill()
                    await catalogGate.wait()
                    return nil
                }
                return catalog
            }, unlockWallets: { _, _ in
                authenticationStarted.fulfill()
                await authenticationGate.wait()
                return .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(.approveMessage(SignMessageAction(
                    subject: .signPersonalMessage, walletId: "wallet", account: account,
                    meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                )))
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        suspendCatalog = true
        let pendingRead = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [catalogStarted], timeout: 2)
        let approve = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let pendingApproval = Task { await controller.dispatchJSON(request: approve, profileIdentifier: nil) }
        await fulfillment(of: [authenticationStarted], timeout: 2)
        catalogGate.resolve(())
        _ = await pendingRead.value
        authenticationGate.resolve(())
        let completed = await pendingApproval.value
        XCTAssertEqual(completed["state"] as? String, "review")
        XCTAssertEqual(preparations, 1)
        XCTAssertNotEqual((completed["review"] as? [String: Any])?["reviewToken"] as? String, token)
    }

    func testNativeDeliveryFencesCachedTransactionMutations() async throws {
        let mutations: [(String, [String: Any]?)] = [
            ("retryTransaction", nil),
            ("applyTransactionEdits", ["mode": "custom", "nonce": "1", "gasPriceGwei": "2"]),
            ("setTransactionSpeed", ["interaction": "ended", "value": 120]),
        ]
        for (subject, payload) in mutations {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 706, provider: .ethereum, method: "signTransaction"
            ), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                transactionApprovalOperations: TransactionApprovalOperations(
                    prepare: { _, _, _ in
                        preparations += 1
                        let source = PopupPreparationSource()
                        source.fail(.gasPriceUnavailable)
                        return source.stream
                    },
                    preflight: { transaction, _ in
                        XCTFail("A mutation must not preflight")
                        return .unavailable(popupTransactionEstimate())
                    }
                ),
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    .approval(popupTransactionAction())
                })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            await store.setNativeDeliveryReceipt(.init(
                nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                owner: popupNativeDeliveryOwner()
            ), handle: snapshot.handle)

            let response = await controller.dispatchJSON(request: try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: payload
            ), profileIdentifier: nil)

            XCTAssertEqual(response["status"] as? String, "ignored", subject)
            XCTAssertEqual(response["state"] as? String, "working", subject)
            XCTAssertEqual(preparations, 1, subject)
        }
    }

    func testPrivatePopupCommandsNeverExposeStoredReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 703, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        _ = try await materializeToken(controller: controller, snapshot: snapshot)
        let reads = await store.loadCount()
        for subject in ["getApprovalState", "retryApproval", "rejectRequest"] {
            let command = try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let reply = popupResponseJSON(controller.privateBrowsingResponse(for: command))
            XCTAssertEqual(Set(reply.keys), ["status", "approval"])
            XCTAssertEqual(reply["status"] as? String, "ignored")
            XCTAssertTrue(reply["approval"] is NSNull)
        }
        let readsAfter = await store.loadCount()
        XCTAssertEqual(readsAfter, reads)
    }

    func testUnavailableStoreNeverLooksLikeCompletedRequest() async throws {
        let store = try ApprovalStoreTestFixture()
        addTeardownBlock { try? await store.cleanup() }
        let snapshot = try await enqueue(popupSnapshot(id: 704, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        try await store.cleanup()
        for subject in ["getApprovalState", "retryApproval", "rejectRequest"] {
            let command = try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let reply = popupResponseJSON(await controller.dispatch(request: command, profileIdentifier: nil))
            XCTAssertEqual(reply["status"] as? String, "unavailable")
            XCTAssertTrue(reply["approval"] is NSNull)
        }
    }

    func testRecoveryWorkerCommandsUseExactNativeEnvelopes() throws {
        func decode(_ values: [String: Any]) throws -> InternalSafariRequest {
            try JSONDecoder().decode(
                InternalSafariRequest.self,
                from: JSONSerialization.data(withJSONObject: values)
            )
        }
        let listing: [String: Any] = [
            "id": 400,
            "subject": "getRecoveryRequests",
            "workflowVersion": ExtensionBridge.workflowVersion,
        ]
        guard case .worker(.getRecoveryRequests) =
            try decode(listing).command else {
            return XCTFail("Expected a worker-only discovery command")
        }
        let token = UUID().uuidString.lowercased()
        let response: [String: Any] = [
            "id": 401,
            "subject": "pollResponse",
            "workflowVersion": ExtensionBridge.workflowVersion,
            "configurationKey": "https://wallet.example",
            "requestToken": token,
            "maintenance": "interactive",
        ]
        guard case .worker(.pollResponse(let identity)) =
            try decode(response).command else {
            return XCTFail("Expected a worker-only response command")
        }
        XCTAssertEqual(identity.response.token.rawValue, token)
        XCTAssertEqual(identity.response.configurationKey, "https://wallet.example")
        XCTAssertEqual(identity.maintenance, .interactive)
        for extra in ["profileIdentifier", "privateBrowsing", "host", "payload", "revisions", "executionDeadline"] {
            for original in [listing, response] {
                var malformed = original
                malformed[extra] = "untrusted"
                XCTAssertThrowsError(try decode(malformed))
            }
        }
        for field in ["configurationKey", "requestToken", "maintenance"] {
            var malformed = response
            malformed.removeValue(forKey: field)
            XCTAssertThrowsError(try decode(malformed))
        }
    }

    func testPendingResponseIsFIFO() async throws {
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try makeStore(clock: { receivedAt })
        let first = try await enqueue(popupSnapshot(
            id: 1,
            createdAt: receivedAt,
            provider: .ethereum
        ), in: store)
        let second = try await enqueue(popupSnapshot(id: 2, createdAt: receivedAt, provider: .unknown), in: store)
        XCTAssertEqual(first.createdAt, second.createdAt)
        XCTAssertLessThan(first.sequence, second.sequence)
        let controller = popupController(store: store)
        let request = try popupCommand(subject: "getPendingRequests", id: 99)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let current = try XCTUnwrap(response["currentRequest"] as? [String: Any])
        XCTAssertEqual(response["pendingCount"] as? Int, 2)
        XCTAssertEqual(response["currentReviewPending"] as? Bool, false)
        XCTAssertEqual(Set(current.keys), ["id", "requestToken", "configurationKey"])
        XCTAssertEqual(current["id"] as? Int, first.handle.id)
        XCTAssertEqual(current["configurationKey"] as? String, first.configurationKey)
        XCTAssertEqual(current["requestToken"] as? String, first.handle.requestToken)
        XCTAssertNil(try JSONSerialization.data(withJSONObject: response.json).range(of: Data(second.handle.requestToken.utf8)))

        let tracking = try popupCommand(subject: "getPendingRequests", id: 99,
            payload: ["id": second.handle.id, "requestToken": second.handle.requestToken])
        let retained = await controller.dispatchJSON(request: tracking, profileIdentifier: nil)
        XCTAssertEqual(retained["currentReviewPending"] as? Bool, true)
        XCTAssertEqual(retained["pendingCount"] as? Int, 2)
        XCTAssertNil(retained["currentRequest"])

        let mismatch = try popupCommand(subject: "getPendingRequests", id: 99,
            payload: ["id": second.handle.id, "requestToken": first.handle.requestToken])
        let replaced = await controller.dispatchJSON(request: mismatch, profileIdentifier: nil)
        XCTAssertEqual(replaced["currentReviewPending"] as? Bool, false)
        XCTAssertEqual((replaced["currentRequest"] as? [String: Any])?["id"] as? Int, first.handle.id)

        let other = await controller.dispatchJSON(request: tracking, profileIdentifier: UUID())
        XCTAssertEqual(other["currentReviewPending"] as? Bool, false)
        XCTAssertEqual(other["pendingCount"] as? Int, 0)
        XCTAssertNil(other["currentRequest"])
    }

    func testPendingResponseCarriesCompletedIdentitiesBeforeQueuedRequests() async throws {
        let store = try makeStore()
        let completed = try await enqueue(popupSnapshot(
            id: 10,
            createdAt: Date(timeIntervalSince1970: 1),
            provider: .ethereum,
            revisions: popupRevisions(ethereum: 2, solana: 3)
        ), in: store)
        let completedResult = await store.bridge.reject(handle: completed.handle)
        XCTAssertEqual(completedResult, .persisted)
        let pending = try await enqueue(popupSnapshot(
            id: 11,
            createdAt: Date(timeIntervalSince1970: 2),
            provider: .solana
        ), in: store)
        let controller = popupController(store: store)
        let request = try popupCommand(subject: "getPendingRequests", id: 99)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let current = try XCTUnwrap(response["currentRequest"] as? [String: Any])
        let completedResponses = try XCTUnwrap(
            response["completedResponses"] as? [[String: Any]]
        )
        XCTAssertEqual(current["id"] as? Int, pending.handle.id)
        XCTAssertEqual(completedResponses.count, 1)
        XCTAssertEqual(completedResponses[0]["id"] as? Int, completed.handle.id)
        XCTAssertEqual(Set(completedResponses[0].keys), ["id", "requestToken", "configurationKey"])
        XCTAssertEqual(
            completedResponses[0]["configurationKey"] as? String,
            completed.configurationKey
        )
        XCTAssertEqual(
            completedResponses[0]["requestToken"] as? String,
            completed.handle.requestToken
        )
        XCTAssertNil(completedResponses[0]["revisions"])
    }

    func testPartialQueuePreservesAppliedTransactionEditsWhileAnotherRequestIsRejected() async throws {
        let store = try makeStore()
        let transaction = try await enqueue(popupSnapshot(id: 12, provider: .ethereum, method: "signTransaction"), in: store)
        let other = try await enqueue(popupSnapshot(id: 13, provider: .solana), in: store)
        let nonceIndexUnavailable = LockedTestValue(false)
        let bridge = await store.makeObserverBridge { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                if nonceIndexUnavailable.value, url.lastPathComponent == "ethereum-nonce-reservations.state" { return .unavailable }
                return read(url, limit)
            }
        }
        let controller = makePopupSessionsForTesting(store: bridge, walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false, executionEnvironment: popupExecutionEnvironment(
                requestProcessor: CompactPopupProcessor { _ in .approval(popupTransactionAction()) }))
        let token = try await materializeToken(controller: controller, snapshot: transaction)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: transaction.handle.id, requestToken: transaction.handle.requestToken,
            reviewToken: token, payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        XCTAssertEqual(edited["status"] as? String, "ok")

        let read = try popupCommand(subject: "getApprovalState", id: transaction.handle.id, requestToken: transaction.handle.requestToken)
        nonceIndexUnavailable.value = true
        let queue = await controller.dispatchJSON(request: try popupCommand(subject: "getPendingRequests", id: 99), profileIdentifier: nil)
        let current = try XCTUnwrap(queue["currentRequest"] as? [String: Any])
        XCTAssertEqual(current["requestToken"] as? String, other.handle.requestToken)
        let deferred = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(deferred["status"] as? String, "unavailable")
        let rejected = await controller.dispatchJSON(request: try popupCommand(subject: "rejectRequest",
            id: other.handle.id, requestToken: other.handle.requestToken), profileIdentifier: nil)
        XCTAssertEqual(rejected["status"] as? String, "ok")

        nonceIndexUnavailable.value = false
        let restored = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let review = try XCTUnwrap(restored["review"] as? [String: Any])
        XCTAssertEqual(review["manualNonce"] as? String, "7")
        XCTAssertEqual((review["editor"] as? [String: Any])?["gasPriceGwei"] as? String, "0.000000025")
    }

    func testReviewPresentationTitlesCoverEveryAction() throws {
        let selection = SelectAccountAction(coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [], network: nil)
        let message = SignMessageAction(subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8))))
        let cases: [(InpageProvider, String?, DappRequestAction, String)] = [
            (.ethereum, "requestAccounts", .selectAccount(selection), Strings.connectWallet),
            (.unknown, nil, .switchAccount(selection), Strings.switchAccount),
            (.ethereum, "signPersonalMessage", .approveMessage(message), message.subject.title),
            (.ethereum, "signTransaction", popupTransactionAction(), Strings.sendTransaction),
            (.ethereum, "addEthereumChain", .addEthereumChain(.init(chainToAdd: popupTestNetwork())), Strings.addNetwork),
        ]
        let presenter = PopupApprovalStatePresenter(environment: popupPresentationEnvironment(), messages: ApplicationServices.shared.messages)
        for (index, item) in cases.enumerated() {
            let raw = try popupSnapshot(id: 430 + index, provider: item.0, method: item.1)
            let binding = try requestBindingForTesting(XCTUnwrap(raw.request))
            let session = PopupRequestSession(intent: try reviewIntentForTesting(binding: binding, action: item.2),
                transactionApprovalOperations: unusedPopupTransactionOperations())
            defer { session.invalidate() }
            guard case .review(let projection) = session.publicPresentation else {
                return XCTFail("Expected projected review")
            }
            XCTAssertEqual(projection.reviewToken, session.reviewToken)
            let state = presenter.state(id: session.handle.id, presentation: session.publicPresentation)
            guard case .review(let review, _, _) = state.content else {
                return XCTFail("Expected review title")
            }
            XCTAssertEqual(review.title, item.3)
        }
    }

    func testStaleReviewTokenRejectsApproveAndMutation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 3, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: 3,
            requestToken: snapshot.handle.requestToken
        )
        let state = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )
        XCTAssertNotNil((state["review"] as? [String: Any])?["reviewToken"] as? String)

        for subject in ["approveRequest", "applyTransactionEdits", "retryTransaction"] {
            let payload: [String: Any]? = subject == "retryTransaction" ? nil : subject == "approveRequest"
                ? [:]
                : ["mode": "suggested"]
            let request = try popupCommand(
                subject: subject,
                id: 3,
                requestToken: snapshot.handle.requestToken,
                reviewToken: UUID().uuidString.lowercased(),
                payload: payload
            )
            let response = await controller.dispatchJSON(
                request: request,
                profileIdentifier: nil
            )
            XCTAssertEqual(response["status"] as? String, "ignored")
        }
        let staleEvents = await store.events()
        XCTAssertTrue(staleEvents.isEmpty)
    }

    func testAddChainApprovalSkipsRevisionsAndRejectUsesSingleActionPath() async throws {
        let store = try makeStore()
        let approved = try await enqueue(popupSnapshot(id: 4, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let reviewToken = try await materializeToken(
            controller: controller,
            snapshot: approved
        )
        let approve = try popupCommand(
            subject: "approveRequest",
            id: 4,
            requestToken: approved.handle.requestToken,
            reviewToken: reviewToken,
            payload: [:]
        )
        let approvalResponse = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let approvalEvents = await store.events()
        XCTAssertEqual(approvalResponse["status"] as? String, "ok")
        XCTAssertEqual(approvalEvents, ["claim", "complete"])
        let approvalWasCommitted = await store.completedApprovalWasCommitted(
            handle: approved.handle
        )
        XCTAssertTrue(approvalWasCommitted)

        let rejected = try await enqueue(popupSnapshot(id: 5, provider: .ethereum, method: "addEthereumChain"), in: store)
        _ = try await materializeToken(
            controller: controller,
            snapshot: rejected
        )
        let reject = try popupCommand(
            subject: "rejectRequest",
            id: 5,
            requestToken: rejected.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: reject,
            profileIdentifier: nil
        )
        let rejectionEvents = await store.events()
        XCTAssertEqual(rejectionEvents.last, "reject")

        XCTAssertThrowsError(try popupCommand(
            subject: "rejectRequest",
            id: 6,
            requestToken: rejected.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased()
        ))
    }

    func testColdControllerRejectsQueuedHandleWithoutMaterializingSession() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 25, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let reject = try popupCommand(
            subject: "rejectRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )

        let response = await controller.dispatchJSON(
            request: reject,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(preparations, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["reject"])
    }

    func testFailedRejectPreservesCachedReviewSession() async throws {
        for (result, expectedStatus) in [
            (ExtensionBridge.StoreMutationResult.ownershipLost, "ignored"),
            (.retryablePersistenceFailure, "unavailable"),
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 27, provider: .ethereum, method: "addEthereumChain"), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                        preparations += 1
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                )
            )
            let originalToken = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )
            await store.forceNextRejectResult(result)
            let reject = try popupCommand(
                subject: "rejectRequest",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )

            let response = await controller.dispatchJSON(
                request: reject,
                profileIdentifier: nil
            )
            let retainedToken = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )

            XCTAssertEqual(response["status"] as? String, expectedStatus)
            XCTAssertEqual(retainedToken, originalToken)
            XCTAssertEqual(preparations, 1)
        }
    }

    private func makeSession() throws -> PopupRequestSession {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 42, name: "switchAccount", provider: .unknown,
            body: [:]
        )
        return PopupRequestSession(intent: try reviewIntentForTesting(
            binding: XCTUnwrap(snapshot.requestBinding),
            action: .switchAccount(SelectAccountAction(
                coinType: nil,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: nil
            ))
        ), transactionApprovalOperations: unusedPopupTransactionOperations())
    }
}

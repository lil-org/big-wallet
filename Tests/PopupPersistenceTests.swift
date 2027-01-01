import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupPersistenceTests: XCTestCase, PopupTestSupport {
    func testImmediateResponsePersistenceShowsWorkingUntilReconciled() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 28, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.suspendNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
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

        XCTAssertEqual(Set(state.json.keys), ["id", "state", "actions", "status"])
        XCTAssertEqual(state["id"] as? Int, snapshot.handle.id)
        XCTAssertEqual(state["state"] as? String, "working")
        XCTAssertNil(state["host"])
        XCTAssertEqual(state["actions"] as? [String], [])
        XCTAssertNil(state["review"])

        try await waitForEvent("completeStarted", store: store)
        for subject in ["getApprovalState", "retryApproval"] {
            let request = try popupCommand(
                subject: subject,
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let current = await controller.dispatchJSON(
                request: request, profileIdentifier: nil
            )
            XCTAssertEqual(current["state"] as? String, "working")
            XCTAssertEqual(current["actions"] as? [String], [])
            XCTAssertNil(current["review"])
        }
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased(),
            payload: [:]
        )
        let approval = await controller.dispatchJSON(
            request: approve, profileIdentifier: nil
        )
        XCTAssertEqual(approval["status"] as? String, "ignored")
        XCTAssertEqual(preparations, 1)
        let workingEvents = await store.events()
        XCTAssertEqual(workingEvents, ["completeStarted"])
        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        let pendingRequest = try popupCommand(subject: "getPendingRequests", id: 99)
        let pending = await controller.dispatchJSON(
            request: pendingRequest,
            profileIdentifier: nil
        )
        XCTAssertNil(pending["currentRequest"])
        let completed = try XCTUnwrap(
            pending["completedResponses"] as? [[String: Any]]
        )
        XCTAssertEqual(pending["pendingCount"] as? Int, 0)
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed[0]["id"] as? Int, snapshot.handle.id)
        XCTAssertEqual(
            completed[0]["requestToken"] as? String,
            snapshot.handle.requestToken
        )
        XCTAssertEqual(preparations, 1)
    }

    func testReadsPreserveCachedErrorUntilIdentityBoundRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 481, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    preparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let originalToken = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.forceNextClaimResult(.unavailable)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: originalToken,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: approve, profileIdentifier: nil
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        for _ in 0..<3 {
            let state = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "error")
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
            XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        for (token, profile) in [
            (UUID().uuidString.lowercased(), nil),
            (snapshot.handle.requestToken, UUID()),
        ] {
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id, requestToken: token
            )
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: profile
            )
            XCTAssertEqual(state["state"] as? String, "missing")
            XCTAssertEqual(state["actions"] as? [String], [])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        var restoredToken: String?
        for _ in 0..<2 {
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "review")
            XCTAssertEqual(state["actions"] as? [String], ["approve", "reject"])
            let token = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(token, originalToken)
            if let restoredToken { XCTAssertEqual(token, restoredToken) }
            restoredToken = token
        }
        XCTAssertEqual(preparations, 2)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testImmediatePersistenceFailureRetriesExplicitlyAndDuplicateRetryDoesNotRestartWork()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 482, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        for _ in 0..<3 {
            let state = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "error")
            XCTAssertEqual(state["actions"] as? [String], ["retry"])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        for (requestToken, profileIdentifier) in [
            (UUID().uuidString.lowercased(), nil),
            (snapshot.handle.requestToken, UUID()),
        ] {
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id, requestToken: requestToken
            )
            let response = await controller.dispatchJSON(
                request: retry,
                profileIdentifier: profileIdentifier
            )
            XCTAssertEqual(response["state"] as? String, "missing")
        }
        XCTAssertEqual(preparations, 1)
        await store.suspendNextCompletion()
        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        for _ in 0..<2 {
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "working")
            XCTAssertEqual(state["actions"] as? [String], [])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 2)
        try await waitForEvent("completeStarted", store: store)
        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        let completed = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertEqual(preparations, 2)
    }

    func testImmediatePersistenceRetryCanMaterializeAReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 484, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextCompletion()
        var preparations = 0
        var requiresReview = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    if requiresReview {
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        requiresReview = true
        let failed = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(preparations, 1)

        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let review = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual(review["state"] as? String, "review")
        XCTAssertEqual(review["actions"] as? [String], ["approve", "reject"])
        let token = try XCTUnwrap((review["review"] as? [String: Any])?["reviewToken"] as? String)
        let repeated = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual((repeated["review"] as? [String: Any])?["reviewToken"] as? String, token)
        XCTAssertEqual(preparations, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["completeFailed"])
    }

    func testOldImmediatePersistenceCompletionPreservesReplacementFailure() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 485, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.suspendNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeStarted", store: store)
        await store.setNativeDeliveryReceipt(.init(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        ), handle: snapshot.handle)
        let nativeOwned = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        XCTAssertEqual(nativeOwned["state"] as? String, "working")
        XCTAssertEqual(preparations, 1)

        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        await store.failNextCompletion()
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        XCTAssertEqual(preparations, 2)
        await store.resumeCompletion(result: .ownershipLost)
        try await waitForEvent("completeResumed", store: store)
        for _ in 0..<3 {
            let failed = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(failed["state"] as? String, "error")
            XCTAssertEqual(failed["actions"] as? [String], ["retry"])
            XCTAssertEqual(failed["error"] as? String, Strings.failedToLoad)
        }
        XCTAssertEqual(preparations, 2)
    }

    func testOldImmediatePersistenceCompletionPreservesReplacementReview() async throws {
        for result in [
            ExtensionBridge.StoreMutationResult.persisted,
            .ownershipLost,
            .retryablePersistenceFailure,
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 486, provider: .ethereum, method: "addEthereumChain"), in: store)
            await store.suspendNextCompletion()
            var preparations = 0
            var requiresReview = false
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                        preparations += 1
                        if requiresReview {
                            return .approval(.addEthereumChain(AddEthereumChainAction(
                                chainToAdd: popupTestNetwork()
                            )))
                        }
                        return .immediate(.failure(.userRejected))
                    }
                )
            )
            let read = try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            _ = await controller.dispatchJSON(request: read, profileIdentifier: nil)
            try await waitForEvent("completeStarted", store: store)
            await store.setNativeDeliveryReceipt(.init(
                nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                owner: popupNativeDeliveryOwner(runtime: UUID())
            ), handle: snapshot.handle)
            let nativeOwned = await controller.dispatchJSON(request: read, profileIdentifier: nil)
            XCTAssertEqual(nativeOwned["state"] as? String, "working")

            await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
            requiresReview = true
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            XCTAssertEqual(preparations, 2)

            await store.resumeCompletion(result: result)
            try await waitForEvent("completeResumed", store: store)
            for _ in 0..<3 {
                let current = await controller.dispatchJSON(request: read, profileIdentifier: nil)
                XCTAssertEqual(current["state"] as? String, "review")
                XCTAssertEqual(current["actions"] as? [String], ["approve", "reject"])
                XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, token)
                XCTAssertNil(current["error"])
            }
            XCTAssertEqual(preparations, 2)
        }
    }

    func testQueueCleanupPreservesOtherProfileReviewAndImmediatePersistence() async throws {
        let store = try makeStore()
        let review = try await enqueue(popupSnapshot(id: 487, provider: .ethereum, method: "addEthereumChain"), in: store)
        let otherProfile = UUID()
        let immediate = try await enqueue(popupSnapshot(
            id: review.handle.id, profileIdentifier: otherProfile, provider: .ethereum
        ), in: store)
        var reviewPreparations = 0
        var immediatePreparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    if request.name == "requestAccounts" {
                        immediatePreparations += 1
                        return .immediate(.failure(.userRejected))
                    }
                    reviewPreparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let reviewToken = try await materializeToken(controller: controller, snapshot: review)
        await store.suspendNextCompletion()
        let readImmediate = try popupCommand(
            subject: "getApprovalState", id: immediate.handle.id,
            requestToken: immediate.handle.requestToken
        )
        _ = await controller.dispatchJSON(request: readImmediate, profileIdentifier: otherProfile)
        try await waitForEvent("completeStarted", store: store)
        let pending = try popupCommand(subject: "getPendingRequests", id: 99)

        for snapshot in [review, immediate] {
            let queue = await controller.dispatchJSON(
                request: pending, profileIdentifier: snapshot.handle.profileIdentifier
            )
            let current = try XCTUnwrap(queue["currentRequest"] as? [String: Any])
            XCTAssertEqual(queue["pendingCount"] as? Int, 1)
            XCTAssertEqual(current["requestToken"] as? String, snapshot.handle.requestToken)
            let currentReviewToken = try await materializeToken(controller: controller, snapshot: review)
            XCTAssertEqual(currentReviewToken, reviewToken)
            let working = await controller.dispatchJSON(
                request: readImmediate, profileIdentifier: otherProfile
            )
            XCTAssertEqual(working["state"] as? String, "working")
            XCTAssertNil(working["review"])
        }
        XCTAssertEqual(reviewPreparations, 1)
        XCTAssertEqual(immediatePreparations, 1)
        let workingEvents = await store.events()
        XCTAssertEqual(workingEvents, ["completeStarted"])

        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        _ = await controller.dispatchJSON(request: pending, profileIdentifier: otherProfile)
        let retainedReviewToken = try await materializeToken(controller: controller, snapshot: review)
        XCTAssertEqual(retainedReviewToken, reviewToken)
        XCTAssertEqual(reviewPreparations, 1)
    }

    func testRetryNeverRematerializesNativeOwnedOrApprovingCachedErrors() async throws {
        for ownership in ["receipt", "nativeClaim", "approving"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 483, provider: .ethereum, method: "addEthereumChain"), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                        preparations += 1
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            await store.forceNextClaimResult(.unavailable)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken,
                reviewToken: token, payload: [:]
            )
            _ = await controller.dispatchJSON(
                request: approve, profileIdentifier: nil
            )
            var nativeClaim: ExtensionBridge.ApprovalClaim?
            defer { nativeClaim?.releaseUnapproved() }
            if ownership == "receipt" {
                await store.setNativeDeliveryReceipt(NativeDeliveryReceipt(
                    nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                    owner: popupNativeDeliveryOwner(runtime: UUID())
                ), handle: snapshot.handle)
            } else if ownership == "nativeClaim" {
                let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: .addEthereumChain)
                guard case .claimed(let claim) = await store.claimNativeExecution(consent: authorization) else { return XCTFail("Expected native execution claim") }
                nativeClaim = claim
            } else {
                try await store.holdForeignClaim(handle: snapshot.handle)
            }
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "working", ownership)
            XCTAssertEqual(state["actions"] as? [String], [], ownership)
            XCTAssertNil(state["review"], ownership)
            XCTAssertEqual(preparations, 1, ownership)
        }
    }

    func testColdControllerShowsWorkingForApprovingSnapshot() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 22, provider: .ethereum, method: "addEthereumChain", phase: .approving), in: store)
        var preparationCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparationCount += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["state"] as? String, "working")
        XCTAssertNil(response["host"])
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
        XCTAssertEqual(preparationCount, 0)
    }

    func testReceiptOwnedApprovalStateInvalidatesCachedReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 31, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparationCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparationCount += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let initial = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let initialToken = try XCTUnwrap((initial["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertEqual(preparationCount, 1)
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        )
        await store.setNativeDeliveryReceipt(receipt, handle: snapshot.handle)

        let owned = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(Set(owned.json.keys), ["id", "state", "actions", "status"])
        XCTAssertEqual(owned["state"] as? String, "working")
        XCTAssertNil(owned["host"])
        XCTAssertNil((owned["review"] as? [String: Any])?["reviewToken"])
        XCTAssertEqual(preparationCount, 1)

        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        let restored = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let restoredToken = try XCTUnwrap((restored["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertNotEqual(restoredToken, initialToken)
        XCTAssertEqual(preparationCount, 2)
    }

    func testCachedControllerShowsWorkingAfterForeignClaim() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 23, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let initial = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        XCTAssertNotNil((initial["review"] as? [String: Any])?["reviewToken"])
        try await store.holdForeignClaim(handle: snapshot.handle)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["state"] as? String, "working")
        XCTAssertNil(response["host"])
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
    }
}

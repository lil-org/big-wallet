import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupTransactionSessionTests: XCTestCase, PopupTestSupport {
    func testTransactionSessionInvalidationCancelsContextAndIgnoresLateResult() async throws {
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: popupReadyTransaction(),
                resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
                walletId: "wallet", account: popupTestAccount()
            ),
            operations: unusedPopupTransactionOperations()
        )
        let gate = makeGate()
        let cancellation = PopupCancellationRecorder()
        let started = expectation(description: "context loading started")
        let finished = expectation(description: "late context returned")
        session.loadContext {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.wait()
                finished.fulfill()
                return "1 ETH"
            } onCancel: {
                cancellation.cancel()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        session.invalidate()
        XCTAssertTrue(cancellation.isCancelled)
        gate.resolve(())
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(session.balance)
    }

    func testTransactionSessionCompletesSynchronousPreflightOnce() async throws {
        let session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            source.resolve(.safe(popupTransactionEstimate()))
            source.resolve(.safe(popupTransactionEstimate()))
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        let result = await session.preflight(token)
        guard case .approved(let checked) = result else {
            return XCTFail("Expected approved transaction")
        }
        XCTAssertEqual(checked.review, token.review)
        XCTAssertEqual(checked.transaction.id, session.snapshot.transaction.id)
        XCTAssertEqual(session.snapshot.phase, .finished)
        XCTAssertNil(session.snapshot.notice)
    }

    func testTransactionSessionRejectsDuplicatesAndFreezesPreparationDuringAuthentication()
        async throws {
        var preparationUpdate: ((TransactionDraft) -> Void)?
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var preflightTransaction: TransactionDraft?
        let session = await makeTransactionApprovalSession(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationUpdate = source.yieldPreparedFields
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                preflightTransaction = transaction
                preflightCompletion = source.resolve
                return try await source.value(cancellation: nil)
            }
        )
        let reviewedTransaction = session.snapshot.transaction
        let token = try XCTUnwrap(session.reserveForPreflight())
        XCTAssertEqual(session.snapshot.phase, .reserved)
        var lateTransaction = reviewedTransaction
        lateTransaction.interpretation = "Unreviewed preparation update"
        preparationUpdate?(lateTransaction)
        XCTAssertNil(session.reserveForPreflight())
        XCTAssertEqual(session.snapshot.transaction.interpretation, reviewedTransaction.interpretation)
        XCTAssertNil(preflightCompletion)
        let approvalTask = Task { @MainActor in
            await session.preflight(token)
        }
        try await waitForCondition { preflightCompletion != nil }
        XCTAssertNil(session.reserveForPreflight())
        let duplicate = await session.preflight(token)
        guard case .invalidated = duplicate else { return XCTFail("Expected duplicate rejection") }
        XCTAssertEqual(session.snapshot.phase, .preflighting)
        XCTAssertEqual(preflightTransaction?.interpretation, reviewedTransaction.interpretation)
        preflightCompletion?(.safe(popupTransactionEstimate()))
        guard case .approved = await approvalTask.value else { return XCTFail("Expected approval") }
    }

    func testTransactionSessionInvalidationWinsAlreadyResumedPreflight() async throws {
        var session: PopupTransactionSession!
        session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            source.resolve(.safe(popupTransactionEstimate()))
            session.invalidate()
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        let result = await session.preflight(token)
        guard case .invalidated = result else {
            return XCTFail("Invalidation must fence a preflight result that has already resumed")
        }
        XCTAssertNil(session.reserveForPreflight())
    }

    func testTransactionSessionAuthenticationRefusalAllowsFreshApproval() async throws {
        var preflightCount = 0
        let session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            preflightCount += 1
            source.resolve(.safe(popupTransactionEstimate()))
            return try await source.value(cancellation: nil)
        }
        let firstToken = try XCTUnwrap(session.reserveForPreflight())
        XCTAssertTrue(session.releaseReservation(firstToken))
        XCTAssertFalse(session.releaseReservation(firstToken))
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(session.snapshot.phase, .ready)
        XCTAssertTrue(session.snapshot.canApprove)
        let nextToken = try XCTUnwrap(session.reserveForPreflight())
        let retried = await session.preflight(nextToken)
        guard case .approved = retried else { return XCTFail("Expected approval") }
        XCTAssertEqual(preflightCount, 1)
    }

    func testTransactionSessionPreflightNoticesRemainPresentable() async throws {
        let cases: [(
            TransactionReviewNotice,
            (TransactionDraft, GasEstimate) -> TransactionFeePreflightResult
        )] = [
            (.feesUpdated, { .walletManagedUpdated(.init(preparedFee: $0.preparedFee!, provenance: $0.feeProvenance), $1) }),
            (.unsafeFees, { .userControlledUnsafe($1) }),
            (.feesUnavailable, { .unavailable($1) }),
        ]
        for (kind, makeResult) in cases {
            let session = await makeTransactionApprovalSession { transaction, _ in
                let source = PopupPreflightSource()
                source.resolve(makeResult(transaction, popupTransactionEstimate()))
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
            let token = try XCTUnwrap(session.reserveForPreflight())
            let result = await session.preflight(token)
            guard case .reviewRequired = result else { return XCTFail("Expected review") }
            XCTAssertEqual(session.snapshot.notice, kind)
            XCTAssertFalse(session.snapshot.notice?.title.isEmpty ?? true)
            XCTAssertNotEqual(session.snapshot.phase, .finished)
        }
    }

    func testTransactionSessionInvalidationRejectsLateAuthentication() async throws {
        var preflightCount = 0
        let session = await makeTransactionApprovalSession { _, _ in
            let source = PopupPreflightSource()
            preflightCount += 1
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        session.invalidate()
        session.invalidate()
        let result = await session.preflight(token)
        guard case .invalidated = result else { return XCTFail("Expected invalidation") }
        XCTAssertNil(session.reserveForPreflight())
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(session.snapshot.phase, .finished)
    }

    func testTransactionSessionInvalidationSettlesPreflightAndIgnoresLateResults()
        async throws {
        let cancellation = PopupCancellationRecorder()
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        let session = await makeTransactionApprovalSession { _, _ in
            let source = PopupPreflightSource()
            preflightCompletion = source.resolve
            return try await source.value(cancellation: cancellation)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        var approvalCompleted = false
        let approvalTask = Task { @MainActor in
            let result = await session.preflight(token)
            approvalCompleted = true
            return result
        }
        try await waitForCondition { preflightCompletion != nil }
        session.invalidate()
        session.invalidate()
        try await waitForCondition { approvalCompleted }
        guard case .invalidated = await approvalTask.value else { return XCTFail("Expected invalidation") }
        XCTAssertTrue(cancellation.isCancelled)
        preflightCompletion?(.safe(popupTransactionEstimate()))
        preflightCompletion?(.unavailable(popupTransactionEstimate()))
        XCTAssertEqual(session.snapshot.phase, .finished)
        XCTAssertNil(session.snapshot.notice)
        XCTAssertFalse(session.snapshot.canApprove)
    }

    func testTransactionResponsesOwnLoadingPresentationAndTransientEditFeedback() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 705, provider: .ethereum, method: "signTransaction"), in: store)
        let transaction = popupReadyTransaction()
        let action = SendTransactionAction(
            transaction: transaction,
            resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
            walletId: "wallet", account: popupTestAccount()
        )
        var finishPreparation: (() -> Void)?
        var preparationInput: TransactionDraft?
        var preparationUpdate: ((TransactionDraft) -> Void)?
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    let source = PopupPreparationSource()
                    preparationInput = incoming
                    preparationUpdate = source.yieldPreparedFields
                    finishPreparation = source.ready
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()

                    return try await source.value(cancellation: nil)
                }
            ),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in .approval(.approveTransaction(action)) }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let preparing = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        let preparingReview = try XCTUnwrap(preparing["review"] as? [String: Any])
        XCTAssertNil(preparingReview["phase"])
        XCTAssertEqual(preparingReview["canBackOffRefresh"] as? Bool, false)
        XCTAssertEqual((preparingReview["feeLines"] as? [String])?.last, Strings.calculating.withEllipsis)

        let complete = try XCTUnwrap(finishPreparation)
        let prepared = popupPreparedTransaction(try XCTUnwrap(preparationInput))
        preparationUpdate?(prepared)
        complete()
        let ready = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let readyReview = try XCTUnwrap(ready["review"] as? [String: Any])
        XCTAssertNil(readyReview["phase"])
        XCTAssertEqual(readyReview["canBackOffRefresh"] as? Bool, true)
        XCTAssertFalse((readyReview["feeLines"] as? [String] ?? []).contains(Strings.calculating.withEllipsis))
        let token = try XCTUnwrap(readyReview["reviewToken"] as? String)
        let edits = try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: ["mode": "custom", "nonce": "1", "gasPriceGwei": "invalid"]
        )
        let invalid = popupResponseJSON(await controller.dispatch(request: edits, profileIdentifier: nil))
        XCTAssertEqual(Set(invalid.keys), ["status", "approval", "editsError"])
        XCTAssertEqual(invalid["status"] as? String, "ok")
        XCTAssertEqual(invalid["editsError"] as? Bool, true)
        let unchanged = try XCTUnwrap(invalid["approval"] as? [String: Any])
        XCTAssertNil(unchanged["editsError"])
        XCTAssertEqual(unchanged as NSDictionary, ready.json.filter { $0.key != "status" } as NSDictionary)
        let refreshed = popupResponseJSON(await controller.dispatch(request: read, profileIdentifier: nil))
        XCTAssertEqual(Set(refreshed.keys), ["status", "approval"])
        XCTAssertEqual(refreshed["approval"] as? NSDictionary, unchanged as NSDictionary)
    }

    func testTransactionPresentationRetainsEditsAndSessionWithoutChangingIntent() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(popupTestAccountDescriptor(), network: popupTransactionNetwork())
        let snapshot = try fixture.enqueue(id: 43, name: "signTransaction", provider: .ethereum, body: [
            "address": popupTestAccount().address,
            "chainId": popupTransactionNetwork().chainIdHexString,
            "object": ["from": popupTestAccount().address,
                       "to": popupReadyTransaction().to,
                       "nonce": "0x0", "gas": "0x5208", "gasPrice": "0xa", "value": "0x0"],
        ])
        let session = PopupRequestSession(intent: try reviewIntentForTesting(
            binding: XCTUnwrap(snapshot.requestBinding), action: popupTransactionAction()
        ), transactionApprovalOperations: popupImmediateTransactionOperations())
        let transaction = try XCTUnwrap(session.transaction)
        defer { session.invalidate() }
        transaction.start()
        await settleTransactionPreparation(transaction)
        guard case .approveTransaction(let original) = session.preparedAction else {
            return XCTFail("Expected transaction intent")
        }
        XCTAssertTrue(transaction.applyEdits(.custom(.init(
            nonce: "7", gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil
        )), chain: popupTransactionNetwork()))
        await settleTransactionPreparation(transaction)
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertTrue(session.returnToReview(token: token))
        XCTAssertNotEqual(session.reviewToken, token)
        session.rotateReviewToken()

        for _ in 0..<2 {
            guard case .review(let presentation) = session.publicPresentation,
                  case .approveTransaction(let action, let presented) = presentation.content,
                  case .approveTransaction(let canonical) = session.preparedAction else {
                return XCTFail("Expected transaction presentation")
            }
            XCTAssertTrue(session.transaction === transaction)
            XCTAssertEqual(presented.snapshot.transaction.decimalNonceString, "7")
            XCTAssertEqual(presented.snapshot.transaction.preparedFee, .legacy(gasPrice: 20))
            XCTAssertEqual(action.transaction.id, original.transaction.id)
            XCTAssertEqual(action.transaction.nonce, original.transaction.nonce)
            XCTAssertEqual(action.transaction.preparedFee, original.transaction.preparedFee)
            XCTAssertEqual(canonical.transaction.nonce, original.transaction.nonce)
            XCTAssertEqual(canonical.transaction.preparedFee, original.transaction.preparedFee)
        }
    }
}

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class TransactionPreflightBoundaryTests: XCTestCase {
    func testPreflightDecisionsPreserveReviewedSigningFields() async throws {
        for result in [TransactionFeePreflightResult.safe(Self.estimate), .userControlledUnsafe(Self.estimate), .unavailable(Self.estimate)] {
            let coordinator = await makeCoordinator { _, _ in result }
            let reviewed = coordinator.snapshot.transaction
            let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
            _ = await coordinator.preflight(reservation)
            assertSameSigningFields(coordinator.snapshot.transaction, reviewed)
        }
    }

    func testEveryPreflightDecisionRejectsAMismatchedEndpoint() async throws {
        let wrongEndpoint = GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 2)
        let update = TransactionFeeUpdate(preparedFee: .legacy(gasPrice: 11), provenance: .init(gasPrice: .automatic))
        for result in [TransactionFeePreflightResult.safe(wrongEndpoint), .walletManagedUpdated(update, wrongEndpoint),
                       .userControlledUnsafe(wrongEndpoint), .unavailable(wrongEndpoint),
                       .nonceChanged(1, wrongEndpoint), .nonceUnavailable(wrongEndpoint)] {
            let coordinator = await makeCoordinator { _, _ in result }
            let reviewed = coordinator.snapshot.transaction
            let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
            guard case .reviewRequired = await coordinator.preflight(reservation) else {
                return XCTFail("A different endpoint chain must require review")
            }
            XCTAssertEqual(coordinator.snapshot.phase, .failed)
            XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
            XCTAssertFalse(coordinator.snapshot.canApprove)
            assertSameSigningFields(coordinator.snapshot.transaction, reviewed)
        }
    }

    func testExpiredEstimateCannotApproveOrChangeTheReviewedTransaction() async throws {
        var expired = Self.estimate
        expired.lookupWasTimely = false
        let update = TransactionFeeUpdate(preparedFee: .legacy(gasPrice: 11), provenance: .init(gasPrice: .automatic))
        for result in [TransactionFeePreflightResult.safe(expired), .walletManagedUpdated(update, expired), .userControlledUnsafe(expired)] {
            let coordinator = await makeCoordinator(preparationEstimate: Self.estimate) { _, _ in result }
            let reviewed = coordinator.snapshot.transaction
            let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
            guard case .reviewRequired = await coordinator.preflight(reservation) else {
                return XCTFail("An expired quote must require review")
            }
            let failed = coordinator.snapshot
            XCTAssertEqual(failed.notice, .feesUnavailable)
            XCTAssertTrue(failed.canRetryPreparation)
            XCTAssertFalse(failed.canApprove)
            XCTAssertFalse(failed.hasVerifiedFeeEstimate)
            XCTAssertNil(coordinator.reserveForPreflight())
            assertSameSigningFields(failed.transaction, reviewed)
        }
    }

    func testTimedOutPreflightOnAnotherChainClearsPreviousFeeControlsUntilRetry() async throws {
        let estimate = GasEstimate(info: .init(recommendedPriorityFee: 1, highPriorityFee: 3),
            nextBaseFee: 2, currentBaseFee: 1, support: .eip1559, endpointChainID: 1)
        let coordinator = await makeCoordinator(preparationEstimate: estimate) { _, _ in
            var expired = GasEstimate(info: nil, nextBaseFee: nil, endpointChainID: 2)
            expired.lookupWasTimely = false
            return .unavailable(expired)
        }
        let reviewed = coordinator.snapshot
        XCTAssertTrue(reviewed.hasVerifiedFeeEstimate)
        XCTAssertNotNil(reviewed.latestWalletSuggestedFee)
        XCTAssertTrue(reviewed.hasGasSpeedInfo)
        XCTAssertEqual(reviewed.transaction.currentBaseFeePerGas, 1)
        XCTAssertEqual(reviewed.transaction.nextBaseFeePerGas, 2)

        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .reviewRequired = await coordinator.preflight(reservation) else {
            return XCTFail("A timed-out quote from another chain must return to review")
        }
        let failed = coordinator.snapshot
        assertSameSigningFields(failed.transaction, reviewed.transaction)
        XCTAssertEqual(failed.notice, .feesUnavailable)
        XCTAssertTrue(failed.canEdit)
        XCTAssertTrue(failed.canRetryPreparation)
        XCTAssertFalse(failed.canApprove)
        XCTAssertFalse(failed.hasVerifiedFeeEstimate)
        XCTAssertNil(failed.latestWalletSuggestedFee)
        XCTAssertFalse(failed.hasGasSpeedInfo)
        XCTAssertNil(failed.transaction.currentBaseFeePerGas)
        XCTAssertNil(failed.transaction.nextBaseFeePerGas)

        let retried = TestGate<Void>()
        coordinator.onSnapshot = { if $0.phase == .ready || $0.phase == .failed { retried.resolve(()) } }
        guard coordinator.retryPreparation() else { return XCTFail("Expected an available retry") }
        await retried.wait()
        let recovered = coordinator.snapshot
        assertSameSigningFields(recovered.transaction, reviewed.transaction)
        XCTAssertTrue(recovered.canApprove)
        XCTAssertNil(recovered.notice)
        XCTAssertTrue(recovered.hasGasSpeedInfo)
        XCTAssertEqual(recovered.latestWalletSuggestedFee, reviewed.latestWalletSuggestedFee)
        XCTAssertEqual(recovered.transaction.currentBaseFeePerGas, 1)
        XCTAssertEqual(recovered.transaction.nextBaseFeePerGas, 2)
    }

    func testFeeUpdateOnlyChangesFeesAndRequiresAnotherApproval() async throws {
        let coordinator = await makeCoordinator { transaction, _ in
            .walletManagedUpdated(.init(preparedFee: .legacy(gasPrice: 11), provenance: transaction.feeProvenance), Self.estimate)
        }
        var expected = coordinator.snapshot.transaction
        expected.replacePreparedFee(.legacy(gasPrice: 11), provenance: expected.feeProvenance)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .reviewRequired = await coordinator.preflight(reservation) else {
            return XCTFail("Updated fees require a new approval")
        }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        XCTAssertEqual(coordinator.snapshot.notice, .feesUpdated)
        assertSameSigningFields(coordinator.snapshot.transaction, expected)
        let updated = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertEqual(reservation.review.fee, .legacy(gasPrice: 10))
        XCTAssertEqual(updated.review.fee, .legacy(gasPrice: 11))
        XCTAssertNotEqual(updated.review, reservation.review)
        guard case .invalidated = await coordinator.preflight(reservation) else {
            return XCTFail("The old review must not preflight the updated fee")
        }
    }

    func testUnexpectedNonceChangeCannotReplaceAnExplicitNonce() async throws {
        let coordinator = await makeCoordinator { _, _ in .nonceChanged(9, Self.estimate) }
        let reviewed = coordinator.snapshot.transaction
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .reviewRequired = await coordinator.preflight(reservation) else {
            return XCTFail("An unsolicited nonce change must stop approval")
        }
        XCTAssertEqual(coordinator.snapshot.phase, .failed)
        XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        assertSameSigningFields(coordinator.snapshot.transaction, reviewed)
    }

    func testSafePreflightRefreshesOnlyFeeContext() async throws {
        let observedAt = ContinuousClock.now.advanced(by: .seconds(-12))
        let coordinator = await makeCoordinator { _, _ in
            .safe(GasEstimate(info: nil, nextBaseFee: 2, currentBaseFee: 1, support: .eip1559, endpointChainID: 1), observedAt: observedAt)
        }
        let reviewed = coordinator.snapshot.transaction
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .approved(let checked) = await coordinator.preflight(reservation) else {
            return XCTFail("A context refresh must preserve approval")
        }
        XCTAssertEqual(checked.review, reservation.review)
        XCTAssertEqual(checked.deadline, observedAt.advanced(by: .seconds(TransactionApprovalOperations.maximumDecisionAge)))
        XCTAssertTrue(checked.isCurrent(at: checked.deadline - .nanoseconds(1)))
        XCTAssertFalse(checked.isCurrent(at: checked.deadline))
        let transaction = checked.transaction
        assertSameSigningFields(transaction, reviewed)
        XCTAssertEqual(transaction.currentBaseFeePerGas, 1)
        XCTAssertEqual(transaction.nextBaseFeePerGas, 2)
        XCTAssertEqual(transaction.interpretation, reviewed.interpretation)
    }

    func testFutureObservationCannotExtendTheSigningWindow() async throws {
        let now = ContinuousClock.now
        let coordinator = await makeCoordinator(monotonicClock: { now }) { _, _ in
            .safe(Self.estimate, observedAt: now + .seconds(60))
        }
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .approved(let checked) = await coordinator.preflight(reservation) else {
            return XCTFail("Expected a bounded preflight")
        }
        XCTAssertEqual(checked.deadline, now + .seconds(30))
    }

    func testPreflightBindsTheReviewedAccountAndNetwork() async throws {
        let coordinator = await makeCoordinator { _, _ in .safe(Self.estimate) }
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .approved(let checked) = await coordinator.preflight(reservation) else {
            return XCTFail("Expected a preflighted transaction")
        }
        let action = SendTransactionAction(testing: checked.transaction, network: Self.network())
        XCTAssertEqual(checked.review, reservation.review)
        let resolved = try XCTUnwrap(checked.resolved(for: action))
        XCTAssertEqual(resolved.review, checked.review)
        XCTAssertEqual(resolved.deadline, checked.deadline)
        XCTAssertNil(checked.resolved(for: .init(testing: checked.transaction, network: Self.network(chainID: 2))))
        XCTAssertNil(checked.resolved(for: .init(testing: checked.transaction, network: Self.network(rpc: "https://other.example"))))
        XCTAssertNil(checked.resolved(for: .init(transaction: checked.transaction, resolvedNetwork: action.resolvedNetwork,
                                                  walletId: "different-wallet", account: action.account)))
    }

    func testReservationCannotMoveBetweenReviewsOfTheSameDraftOnDifferentEndpoints() async throws {
        let draft = Self.transaction
        let first = await makeCoordinator(action: .init(testing: draft, network: Self.network())) { _, _ in .safe(Self.estimate) }
        let other = SendTransactionAction(testing: draft, network: Self.network(rpc: "https://other.example"))
        let second = await makeCoordinator(action: other) { _, _ in .safe(Self.estimate) }
        let firstReservation = try XCTUnwrap(first.reserveForPreflight())
        let secondReservation = try XCTUnwrap(second.reserveForPreflight())
        XCTAssertNotEqual(firstReservation.review, secondReservation.review)
        XCTAssertFalse(second.releaseReservation(firstReservation))
        guard case .invalidated = await second.preflight(firstReservation) else {
            return XCTFail("A reservation cannot authorize preflight on another endpoint")
        }
        guard case .approved(let checked) = await second.preflight(secondReservation) else {
            return XCTFail("The original reservation should remain usable")
        }
        XCTAssertEqual(checked.review, secondReservation.review)
    }

    func testEditingACopyCannotChangePreflightedSigningFields() async throws {
        let coordinator = await makeCoordinator { _, _ in .safe(Self.estimate) }
        let original = coordinator.snapshot.transaction
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        guard case .approved(let checked) = await coordinator.preflight(reservation) else {
            return XCTFail("Expected a preflighted transaction")
        }
        let entry = try XCTUnwrap(EthereumAccessListEntry(address: original.from, storageKeys: []))
        let edits: [(inout TransactionDraft) -> Void] = [
            { $0.nonce = "0x1" },
            { $0.setSuggestedNonce("0x0") },
            { $0.gas = "0x6000" },
            { $0.estimatedGasLimit = "0x6000" },
            { $0.replacePreparedFee(.legacy(gasPrice: 20), provenance: .init(gasPrice: .manual)) },
            { $0.accessList.append(entry) },
        ]
        for edit in edits {
            var candidate = checked.transaction
            edit(&candidate)
            let changed = ReviewedTransaction(candidate, reviewedNetwork: .init(network: Self.network(), source: .custom),
                                              approvedAccount: checked.review.approvedAccount)
            XCTAssertNotEqual(changed, checked.review)
            assertSameSigningFields(checked.transaction, original)
        }
        var edited = checked.transaction
        edited.currentBaseFeePerGas = 2
        XCTAssertEqual(edited.currentBaseFeePerGas, 2)
        XCTAssertNil(checked.transaction.currentBaseFeePerGas)
        XCTAssertEqual(checked.review, reservation.review)
    }

    private func makeCoordinator(action: SendTransactionAction? = nil,
                                 preparationEstimate: GasEstimate? = nil,
                                 monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                                 preflight: @escaping TransactionApprovalOperations.Preflight) async -> TransactionApprovalCoordinator {
        let ready = TestGate<Void>()
        let operations = TransactionApprovalOperations(
            prepare: { transaction, _, _ in
                AsyncThrowingStream { continuation in
                    if let preparationEstimate { continuation.yield(.feeEstimate(preparationEstimate)) }
                    continuation.yield(.ready)
                    continuation.finish()
                }
            },
            preflight: preflight
        )
        let coordinator = TransactionApprovalCoordinator(
            action: action ?? .init(testing: Self.transaction, network: Self.network()),
            operations: operations,
            monotonicClock: monotonicClock,
            onSnapshot: { if $0.phase == .ready { ready.resolve(()) } }
        )
        coordinator.startPreparation(forceGasCheck: false)
        await ready.wait()
        return coordinator
    }

    private static func network(chainID: Int = 1, rpc: String = "https://rpc.example") -> EthereumNetwork {
        EthereumNetwork(chainId: chainID, name: "Ethereum", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: rpc)!), isTestnet: false, mightShowPrice: false, explorer: nil)
    }

    private static var transaction: TransactionDraft {
        TransactionDraft(from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002", nonce: "0x0", gas: "0x5208",
            value: "0x0", data: "0x", feeIntent: .legacy(gasPrice: 10),
            preparedFee: .legacy(gasPrice: 10), feeSource: .automatic)
    }

    private static var estimate: GasEstimate {
        GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, gasPrice: 10, endpointChainID: 1)
    }

    private func assertSameSigningFields(_ actual: TransactionDraft, _ expected: TransactionDraft,
        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.id, expected.id, file: file, line: line)
        XCTAssertEqual(actual.from, expected.from, file: file, line: line)
        XCTAssertEqual(actual.to, expected.to, file: file, line: line)
        XCTAssertEqual(actual.nonce, expected.nonce, file: file, line: line)
        XCTAssertEqual(actual.nonceIsAutomatic, expected.nonceIsAutomatic, file: file, line: line)
        XCTAssertEqual(actual.gas, expected.gas, file: file, line: line)
        XCTAssertEqual(actual.value, expected.value, file: file, line: line)
        XCTAssertEqual(actual.data, expected.data, file: file, line: line)
        XCTAssertEqual(actual.accessList, expected.accessList, file: file, line: line)
        XCTAssertEqual(actual.preparedFee, expected.preparedFee, file: file, line: line)
        XCTAssertEqual(actual.feeProvenance, expected.feeProvenance, file: file, line: line)
    }
}

import Foundation
import XCTest
import Synchronization
import WalletDomain
@testable import WalletAuthority
import WalletRuntimeTestSupport

@MainActor
final class TransactionApprovalCoordinatorTests: XCTestCase {
    func testPreparationStateRequiresCurrentTerminalSuccess() async {
        let firstTransactionID = UUID()
        let secondTransactionID = UUID()
        var state = TransactionPreparationState()

        let firstAttempt = state.beginPreparation(
            for: firstTransactionID
        )
        state.beginEditing(secondTransactionID)
        XCTAssertFalse(
            state.markReady(
                attemptID: firstAttempt,
                transactionID: firstTransactionID
            )
        )

        let secondAttempt = state.beginPreparation(
            for: secondTransactionID
        )
        XCTAssertTrue(
            state.markReady(
                attemptID: secondAttempt,
                transactionID: secondTransactionID
            )
        )
        XCTAssertTrue(
            state.canApprove(
                transactionID: secondTransactionID,
                transactionIsReady: true
            )
        )

        state.finish()
        XCTAssertEqual(state.phase, .finished)
        XCTAssertFalse(state.allowsMutation)
    }


    func testPreparationStateSerializesReservationAndPreflight() async {
        let transactionID = UUID()
        var state = TransactionPreparationState()
        let preparedAttempt = state.beginPreparation(for: transactionID)
        XCTAssertTrue(state.markReady(attemptID: preparedAttempt, transactionID: transactionID))
        XCTAssertNil(state.beginPreflight(for: transactionID))
        let first = state.reserveForPreflight(for: transactionID)!
        XCTAssertEqual(first, preparedAttempt + 1)
        XCTAssertFalse(state.allowsMutation)
        XCTAssertTrue(state.restoreReady(attemptID: first, transactionID: transactionID))
        XCTAssertNil(state.beginPreflight(for: transactionID))
        let second = state.reserveForPreflight(for: transactionID)!
        XCTAssertGreaterThan(second, first)
        XCTAssertEqual(state.beginPreflight(for: transactionID), second)
        XCTAssertTrue(state.beginUnsafeFeeEditing(attemptID: second, transactionID: transactionID))
        XCTAssertEqual(state.phase, .editing)
        XCTAssertEqual(state.attemptID, second + 1)
    }


    func testReservationRequiresReadyStateAndRejectsDuplicates() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        XCTAssertNil(coordinator.reserveForPreflight())
        await prepareToReady(coordinator, stub: stub)
        XCTAssertNotNil(coordinator.reserveForPreflight())
        XCTAssertNil(coordinator.reserveForPreflight())
        XCTAssertEqual(coordinator.snapshot.phase, .reserved)
        XCTAssertFalse(coordinator.snapshot.canApprove)
    }


    func testStartingPreparationPublishesFreshAttemptAndForwardsForcePolicy() async {
        let transaction = Self.makeReadyTransaction()
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        coordinator.startPreparation(forceGasCheck: true)
        let initial = coordinator.snapshot
        XCTAssertEqual(initial.phase, .preparing)
        XCTAssertEqual(initial.attemptID, 1)
        XCTAssertEqual(initial.transaction.id, transaction.id)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertEqual(stub.preparationCalls[0].transaction.id, transaction.id)
        XCTAssertTrue(stub.preparationCalls[0].forceGasCheck)

        coordinator.startPreparation(forceGasCheck: false)
        XCTAssertGreaterThan(coordinator.snapshot.attemptID, initial.attemptID)
        XCTAssertEqual(coordinator.snapshot.transaction.id, transaction.id)
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertTrue(stub.preparationCalls[1].forceGasCheck)
        await waitForCancellation(stub.preparationCalls[0].cancellation)
    }


    func testPreparationPublishesFrozenAndReleasedQuotes() async {
        var transaction = Self.makeReadyTransaction(gasPrice: 120)
        transaction.currentBaseFeePerGas = 100
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub, recorder: recorder)
        coordinator.startPreparation(forceGasCheck: false)
        let initial = coordinator.snapshot
        XCTAssertTrue(initial.hasGasSpeedInfo)
        XCTAssertEqual(initial.speedPriorityFeePerGas, 20)
        XCTAssertEqual(initial.gasSliderPosition, GasSpeedConfiguration.recommendedSliderPosition)

        let call = stub.preparationCalls[0]
        call.onFeeEstimate(Self.makeEstimate())
        await waitForSnapshot(coordinator) { _ in recorder.snapshots.count == 2 }
        coordinator.beginSliderInteraction()
        XCTAssertEqual(recorder.snapshots.count, 2)
        let newInfo = GasPriceInfo(recommendedPriorityFee: 100, highPriorityFee: 200)
        call.onFeeEstimate(.init(info: newInfo, nextBaseFee: 100, support: .eip1559))
        await waitForSnapshot(coordinator) { _ in recorder.snapshots.count == 3 }
        let frozen = coordinator.snapshot
        XCTAssertTrue(frozen.hasVerifiedFeeEstimate)
        XCTAssertEqual(frozen.gasSliderPosition, initial.gasSliderPosition)
        XCTAssertEqual(frozen.speedPriorityFeePerGas, 20)
        XCTAssertEqual(frozen.transaction.feeProvenance, transaction.feeProvenance)

        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(recorder.snapshots.count, 4)
        let released = coordinator.snapshot
        XCTAssertEqual(released.gasSliderPosition, transaction.currentFeeInRelationTo(info: newInfo))
        XCTAssertEqual(released.transaction.id, transaction.id)
        XCTAssertEqual(released.transaction.preparedFee, transaction.preparedFee)
        XCTAssertEqual(released.transaction.feeProvenance, transaction.feeProvenance)
        XCTAssertEqual(released.attemptID, initial.attemptID)
        XCTAssertEqual(frozen.gasSliderPosition, initial.gasSliderPosition)
        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(recorder.snapshots.count, 4)
        XCTAssertEqual(stub.preparationCalls.count, 1)
    }


    func testOneShotSelectionFreezesNewQuoteAndRejectsStaleEstimate() async {
        var transaction = Self.makeReadyTransaction(gasPrice: 101)
        transaction.currentBaseFeePerGas = 100
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub, recorder: recorder)
        let initialInfo = GasPriceInfo(recommendedPriorityFee: 1, highPriorityFee: 2)
        await prepareToReady(coordinator, stub: stub, estimate: .init(info: initialInfo, nextBaseFee: 100))
        let firstAttempt = coordinator.snapshot.attemptID
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 50))
        let selected = coordinator.snapshot
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertEqual(selected.gasSliderPosition, 50)
        XCTAssertEqual(selected.transaction.feeProvenance.gasPrice, .slider)
        XCTAssertEqual(selected.speedPriorityFeePerGas, 1)
        XCTAssertNotEqual(selected.attemptID, firstAttempt)

        let newInfo = GasPriceInfo(recommendedPriorityFee: 100, highPriorityFee: 200)
        let newEstimate = GasEstimate(info: newInfo, nextBaseFee: 100)
        stub.preparationCalls[0].onFeeEstimate(newEstimate)
        await waitForCancellation(stub.preparationCalls[0].cancellation)
        XCTAssertFalse(coordinator.snapshot.hasVerifiedFeeEstimate)
        XCTAssertEqual(coordinator.snapshot.gasSliderPosition, 50)

        let count = recorder.snapshots.count
        stub.preparationCalls[1].onFeeEstimate(newEstimate)
        await waitForSnapshot(coordinator) { _ in recorder.snapshots.count == count + 1 }
        let pending = coordinator.snapshot
        XCTAssertEqual(pending.gasSliderPosition, 50)
        XCTAssertEqual(pending.transaction.preparedFee, selected.transaction.preparedFee)
        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(recorder.snapshots.count, count + 2)
        let released = coordinator.snapshot
        XCTAssertEqual(released.gasSliderPosition, released.transaction.currentFeeInRelationTo(info: newInfo))
        XCTAssertEqual(released.attemptID, selected.attemptID)
        XCTAssertEqual(released.transaction.feeProvenance, selected.transaction.feeProvenance)
        XCTAssertEqual(pending.gasSliderPosition, 50)
    }


    func testManualEditsPublishFallbackAndNonceOnlyEditsRetainIt() async {
        var transaction = Self.makeReadyTransaction(gasPrice: 120)
        transaction.currentBaseFeePerGas = 100
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub, recorder: recorder)
        await prepareToReady(coordinator, stub: stub)
        XCTAssertTrue(coordinator.apply(edits: .init(gasPrice: 140)))
        let edited = coordinator.snapshot
        XCTAssertEqual(edited.phase, .editing)
        XCTAssertTrue(edited.hasGasSpeedInfo)
        XCTAssertEqual(edited.speedPriorityFeePerGas, 40)
        XCTAssertEqual(edited.gasSliderPosition, GasSpeedConfiguration.recommendedSliderPosition)
        XCTAssertEqual(edited.transaction.feeProvenance.gasPrice, .manual)

        XCTAssertTrue(coordinator.apply(edits: .init(nonce: 1)))
        let nonceEdited = coordinator.snapshot
        XCTAssertEqual(nonceEdited.transaction.decimalNonceString, "1")
        XCTAssertEqual(nonceEdited.transaction.feeProvenance, edited.transaction.feeProvenance)
        XCTAssertEqual(nonceEdited.gasSliderPosition, edited.gasSliderPosition)
        XCTAssertEqual(nonceEdited.speedPriorityFeePerGas, edited.speedPriorityFeePerGas)
        let count = recorder.snapshots.count
        XCTAssertFalse(coordinator.apply(edits: .init()))
        XCTAssertEqual(recorder.snapshots.count, count)
        XCTAssertEqual(coordinator.snapshot.transaction.id, nonceEdited.transaction.id)
    }


    func testPreparingSnapshotInvalidationPreventsDispatch() {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.onSnapshot = { [weak coordinator] snapshot in
            if snapshot.phase == .preparing { coordinator?.invalidate() }
        }
        coordinator.startPreparation(forceGasCheck: false)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        XCTAssertTrue(stub.preparationCalls.isEmpty)
    }


    func testPreparingSnapshotRestartDispatchesOnlyReplacement() {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        var restarted = false
        coordinator.onSnapshot = { [weak coordinator] snapshot in
            guard snapshot.phase == .preparing, !restarted else { return }
            restarted = true
            coordinator?.startPreparation(forceGasCheck: true)
        }
        coordinator.startPreparation(forceGasCheck: false)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertTrue(stub.preparationCalls[0].forceGasCheck)
        XCTAssertEqual(coordinator.snapshot.attemptID, 2)
        XCTAssertFalse(stub.preparationCalls[0].cancellation.isCancelled)
    }


    func testReservedSnapshotInvalidationDoesNotReturnReservation() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        coordinator.onSnapshot = { [weak coordinator] snapshot in
            if snapshot.phase == .reserved { coordinator?.invalidate() }
        }
        XCTAssertNil(coordinator.reserveForPreflight())
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        XCTAssertTrue(stub.preflightCalls.isEmpty)
        await waitForCancellation(stub.preparationCalls[0].cancellation)
    }


    func testNewAttemptCancelsPriorBeforeStartingAndStaleResultCannotClearNewerHandle() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)

        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let first = stub.preparationCalls[0]
        coordinator.startPreparation(forceGasCheck: true)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count > 1)
        let second = stub.preparationCalls[1]

        await waitForCancellation(first.cancellation)
        XCTAssertTrue(first.cancellation.isCancelled)
        XCTAssertTrue(first.cancellation.isCancelled)

        var staleUpdate = first.transaction
        staleUpdate.interpretation = "stale"
        first.yieldPreparedFields(staleUpdate)
        first.onFeeEstimate(Self.makeEstimate())
        first.fail(.gasEstimationFailed)
        await waitForSnapshot(coordinator) { ($0.phase) == (.preparing) }
        XCTAssertEqual(coordinator.snapshot.phase, .preparing)
        XCTAssertNil(coordinator.snapshot.transaction.interpretation)
        await waitForSnapshot(coordinator) { !($0.hasVerifiedFeeEstimate) }
        XCTAssertFalse(coordinator.snapshot.hasVerifiedFeeEstimate)
        XCTAssertTrue(!(second.cancellation.isCancelled))
        XCTAssertFalse(second.cancellation.isCancelled)

        coordinator.startPreparation(forceGasCheck: false)
        await waitForCancellation(second.cancellation)
        XCTAssertTrue(second.cancellation.isCancelled)
        XCTAssertTrue(second.cancellation.isCancelled)
        await waitForCalls(stub, .preparation, count: 3)
        XCTAssertTrue(stub.preparationCalls.count > 2 && (!(stub.preparationCalls[2].cancellation.isCancelled)))
        XCTAssertFalse(
            stub.preparationCalls[2].cancellation.isCancelled
        )
    }


    func testReadinessPreservesAcceptedInterpretation() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let call = stub.preparationCalls[0]

        var updated = call.transaction
        updated.interpretation = "Latest accepted update"
        call.yieldPreparedFields(updated)

        call.ready()

        await waitForSnapshot(coordinator) { ($0.phase) == (.ready) }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        await waitForSnapshot(coordinator) { ($0.transaction.interpretation) == ("Latest accepted update") }
        XCTAssertEqual(
            coordinator.snapshot.transaction.interpretation,
            "Latest accepted update"
        )
    }


    func testLatePreparationUpdateAfterCompletionUpdatesReadySnapshot() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let call = stub.preparationCalls[0]

        call.ready()
        await waitForSnapshot(coordinator) { ($0.phase) == (.ready) }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        await waitForSnapshot(coordinator) { $0.canApprove }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertTrue(!(call.cancellation.isCancelled))
        XCTAssertFalse(call.cancellation.isCancelled)

        var lateUpdate = call.transaction
        lateUpdate.interpretation = "Late interpretation"
        call.yieldPreparedFields(lateUpdate)

        await waitForSnapshot(coordinator) { ($0.phase) == (.ready) }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        await waitForSnapshot(coordinator) { ($0.transaction.interpretation) == ("Late interpretation") }
        XCTAssertEqual(
            coordinator.snapshot.transaction.interpretation,
            "Late interpretation"
        )
        await waitForSnapshot(coordinator) { $0.canApprove }
        XCTAssertTrue(coordinator.snapshot.canApprove)
    }


    func testLatePreparationUpdateIsIgnoredAfterReadyAdvancesToPreflight() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let preparation = stub.preparationCalls[0]
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }

        let preflightTask = startPreflight(coordinator)
        await waitForSnapshot(coordinator) { ($0.phase) == (.preflighting) }
        XCTAssertEqual(coordinator.snapshot.phase, .preflighting)
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue((stub.preflightCalls.count) == (1))
        XCTAssertEqual(stub.preflightCalls.count, 1)

        var lateUpdate = preparation.transaction
        lateUpdate.interpretation = "Too late"
        preparation.yieldPreparedFields(lateUpdate)

        await waitForSnapshot(coordinator) { ($0.phase) == (.preflighting) }
        XCTAssertEqual(coordinator.snapshot.phase, .preflighting)
        XCTAssertNil(coordinator.snapshot.transaction.interpretation)
        preflightTask.cancel()
        _ = await preflightTask.value
    }


    func testSynchronousCompletionCannotRetainOldHandleOrOverwriteReentrantRequest() async {
        let stub = ApprovalOperationsStub()
        var coordinator: TransactionApprovalCoordinator!
        var didRestart = false
        stub.synchronousPreparation = { call in
            guard stub.preparationCalls.count == 1 else { return }
            call.ready()
        }
        coordinator = TransactionApprovalCoordinator(
            action: .init(testing: Self.makeReadyTransaction(), network: Self.makeNetwork()),
            operations: stub.operations
        ) { snapshot in
            guard snapshot.phase == .ready,
                  !didRestart else {
                return
            }
            didRestart = true
            coordinator.startPreparation(forceGasCheck: false)
        }

        coordinator.startPreparation(forceGasCheck: false)

        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        await waitForCalls(stub, .preparation, count: 1)
        await waitForCancellation(stub.preparationCalls[0].cancellation)
        XCTAssertTrue(stub.preparationCalls.count > 0 && (stub.preparationCalls[0].cancellation.isCancelled))
        XCTAssertTrue(stub.preparationCalls[0].cancellation.isCancelled)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count > 1 && (!(stub.preparationCalls[1].cancellation.isCancelled)))
        XCTAssertFalse(stub.preparationCalls[1].cancellation.isCancelled)
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 2)
        await waitForCancellation(stub.preparationCalls[1].cancellation)
        XCTAssertTrue(stub.preparationCalls.count > 1 && (stub.preparationCalls[1].cancellation.isCancelled))
        XCTAssertTrue(stub.preparationCalls[1].cancellation.isCancelled)
    }


    func testFailureRetryPreservesForcePolicyAndClearsUnverifiedBaseFees() async {
        let stub = ApprovalOperationsStub()
        var transaction = Self.makeReadyTransaction()
        transaction.currentBaseFeePerGas = 11
        transaction.nextBaseFeePerGas = 12
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        coordinator.startPreparation(forceGasCheck: true)
        stub.preparationCalls[0].fail(.gasEstimationFailed)
        await waitForSnapshot(coordinator) { $0.phase == .failed }
        XCTAssertNil(coordinator.snapshot.transaction.currentBaseFeePerGas)
        XCTAssertNil(coordinator.snapshot.transaction.nextBaseFeePerGas)
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.gasEstimationFailed))
        XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
        XCTAssertTrue(coordinator.retryPreparation())
        XCTAssertFalse(coordinator.retryPreparation())
        XCTAssertNil(coordinator.snapshot.notice)
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertTrue(stub.preparationCalls[1].forceGasCheck)
        XCTAssertEqual(stub.preparationCalls[1].transaction.nonce, transaction.nonce)
        XCTAssertNil(coordinator.snapshot.suggestedNonce)
    }


    func testInitialFeeTimeoutRequiresAUsableQuoteBeforeRetryCanEnableApproval() async throws {
        let request = Self.makeReadyTransaction()
        let fee = PreparedTransactionFee.eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 200)
        let transaction = TransactionDraft(from: request.from, to: request.to, gas: request.gas, value: request.value,
                                      data: request.data, preparedFee: fee, feeSource: .dapp)
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        coordinator.startPreparation(forceGasCheck: false)
        let initial = try XCTUnwrap(stub.preparationCalls.last)
        initial.yield(.nonce("0x1"))
        initial.fail(.gasPriceUnavailable)
        await waitForSnapshot(coordinator) { $0.canRetryPreparation }

        XCTAssertTrue(coordinator.retryPreparation())
        let missingBaseFee = try XCTUnwrap(stub.preparationCalls.last)
        missingBaseFee.onFeeEstimate(Self.makeUnknownEstimate())
        missingBaseFee.ready()
        await waitForSnapshot(coordinator) { $0.phase != .preparing }
        guard coordinator.snapshot.phase == .failed else { return XCTFail("The supplied fee caps still need a live base fee") }
        XCTAssertTrue(coordinator.snapshot.canEdit)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertNil(coordinator.reserveForPreflight())
        XCTAssertTrue(stub.preflightCalls.isEmpty)

        XCTAssertTrue(coordinator.retryPreparation())
        let recovered = try XCTUnwrap(stub.preparationCalls.last)
        recovered.onFeeEstimate(Self.makeUnknownEstimate(currentBaseFee: 100))
        recovered.ready()
        await waitForSnapshot(coordinator) { $0.phase != .preparing }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, fee)
        XCTAssertNotNil(coordinator.reserveForPreflight())
        XCTAssertTrue(stub.preflightCalls.isEmpty)
    }

    func testEstimateBeforeFailurePreservesVerifiedBaseFees() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let call = stub.preparationCalls[0]

        call.onFeeEstimate(Self.makeEstimate())
        call.fail(.gasEstimationFailed)

        await waitForSnapshot(coordinator) { $0.hasVerifiedFeeEstimate }
        XCTAssertTrue(coordinator.snapshot.hasVerifiedFeeEstimate)
        await waitForSnapshot(coordinator) { ($0.transaction.currentBaseFeePerGas) == (90) }
        XCTAssertEqual(
            coordinator.snapshot.transaction.currentBaseFeePerGas,
            90
        )
        await waitForSnapshot(coordinator) { ($0.transaction.nextBaseFeePerGas) == (100) }
        XCTAssertEqual(
            coordinator.snapshot.transaction.nextBaseFeePerGas,
            100
        )
    }


    func testEditsInvalidateTransactionAttemptAndClearRecoveryNotice() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        stub.preparationCalls[0].fail(.gasEstimationFailed)
        await waitForSnapshot(coordinator) { $0.notice != nil }
        let oldTransactionID = coordinator.snapshot.transaction.id
        let oldAttemptID = coordinator.snapshot.attemptID
        XCTAssertTrue(coordinator.apply(edits: TransactionDraft.Edits(nonce: 1)))
        XCTAssertNotEqual(coordinator.snapshot.transaction.id, oldTransactionID)
        XCTAssertGreaterThan(coordinator.snapshot.attemptID, oldAttemptID)
        XCTAssertNil(coordinator.snapshot.notice)
        XCTAssertFalse(coordinator.retryPreparation())
        XCTAssertEqual(stub.preparationCalls.count, 1)
    }


    func testReleasingReservationRestoresReadyWithoutPreflight() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        await waitForCancellation(stub.preparationCalls[0].cancellation)
        XCTAssertTrue(stub.preparationCalls[0].cancellation.isCancelled)
        XCTAssertFalse(coordinator.snapshot.allowsMutation)
        XCTAssertTrue(coordinator.releaseReservation(reservation))
        XCTAssertFalse(coordinator.releaseReservation(reservation))
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertTrue(stub.preflightCalls.isEmpty)
    }


    func testReservationStartsOnePreflightAndRejectsDuplicateCalls() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertTrue(stub.preflightCalls.isEmpty)
        let task = Task { await coordinator.preflight(reservation) }
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        guard case .invalidated = await coordinator.preflight(reservation) else {
            return XCTFail("A consumed reservation must not start another preflight")
        }
        let cancelledDuplicate = Task { await coordinator.preflight(reservation) }
        cancelledDuplicate.cancel()
        guard case .invalidated = await cancelledDuplicate.value else {
            return XCTFail("A cancelled duplicate must be rejected")
        }
        XCTAssertEqual(coordinator.snapshot.phase, .preflighting)
        XCTAssertFalse(coordinator.releaseReservation(reservation))
        let call = stub.preflightCalls[0]
        call.completion(.safe(Self.makeEstimate()))
        guard case .approved = await task.value else { return XCTFail("Expected the original preflight") }
        XCTAssertEqual(stub.preflightCalls.count, 1)
    }


    func testInvalidationRejectsReservedTransactionBeforePreflight() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        coordinator.invalidate()
        guard case .invalidated = await coordinator.preflight(reservation) else { return XCTFail("Expected invalidation") }
        XCTAssertTrue(stub.preflightCalls.isEmpty)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
    }


    func testReleasedReservationCannotAuthorizeFreshAttempt() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let first = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertTrue(coordinator.releaseReservation(first))
        let second = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertNotEqual(first, second)
        guard case .invalidated = await coordinator.preflight(first) else { return XCTFail("Expected stale reservation") }
        XCTAssertEqual(coordinator.snapshot.phase, .reserved)
        XCTAssertTrue(stub.preflightCalls.isEmpty)
        let task = Task { await coordinator.preflight(second) }
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        let call = stub.preflightCalls[0]
        call.completion(.safe(Self.makeEstimate()))
        guard case .approved = await task.value else { return XCTFail("Expected fresh preflight") }
    }


    func testPreflightingSnapshotInvalidationPreventsDispatch() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        coordinator.onSnapshot = { [weak coordinator] snapshot in
            if snapshot.phase == .preflighting {
                coordinator?.invalidate()
            }
        }

        guard case .invalidated = await coordinator.preflight(reservation) else {
            return XCTFail("Snapshot invalidation must settle the caller before dispatch")
        }
        XCTAssertTrue(stub.preflightCalls.isEmpty)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
    }


    func testPreflightNoticeCallbackCannotClearRetriedPreparation() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: Self.makeReadyTransaction(gasPrice: 150), stub: stub)
        defer { coordinator.invalidate() }
        await prepareToReady(coordinator, stub: stub)
        var didRetry = false
        coordinator.onSnapshot = { [weak coordinator] snapshot in
            if snapshot.notice == .feesUnavailable {
                didRetry = coordinator?.retryPreparation() == true
            }
        }
        let task = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        let call = try XCTUnwrap(stub.preflightCalls.first)
        call.completion(.unavailable(Self.makeEstimate()))

        guard case .invalidated = await task.value else {
            return XCTFail("The reentrant retry must invalidate the old preflight")
        }
        XCTAssertTrue(didRetry)
        XCTAssertEqual(stub.preparationCalls.count, 2)
        let preparation = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertFalse(preparation.cancellation.isCancelled)
        XCTAssertEqual(coordinator.snapshot.phase, .preparing)
        preparation.onFeeEstimate(Self.makeLegacyEstimate())
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertNil(coordinator.snapshot.notice)
    }


    func testInvalidationSettlesPreflightBeforeUncooperativeOperation() async throws {
        let stub = ApprovalOperationsStub()
        let transaction = Self.makeReadyTransaction()
        let release = TestGate<TransactionFeePreflightResult>()
        defer { release.resolve(.safe(Self.makeEstimate())) }
        let entered = expectation(description: "preflight entered")
        let returned = expectation(description: "preflight returned")
        let settled = expectation(description: "caller settled before preflight returned")
        var operationReturned = false
        let coordinator = TransactionApprovalCoordinator(
            action: .init(testing: transaction, network: Self.makeNetwork()),
            operations: .init(prepare: stub.operations.prepare, preflight: { _, _ in
                entered.fulfill()
                let result = await release.wait()
                operationReturned = true
                returned.fulfill()
                return result
            })
        )
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        let task = Task {
            let result = await coordinator.preflight(reservation)
            settled.fulfill()
            return result
        }
        await fulfillment(of: [entered], timeout: 2)
        coordinator.invalidate()
        coordinator.invalidate()
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertFalse(operationReturned)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        release.resolve(.safe(Self.makeEstimate()))
        guard case .invalidated = await task.value else { return XCTFail("Invalidation must settle the waiter") }
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertTrue(operationReturned)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        XCTAssertNil(coordinator.snapshot.notice)
    }


    func testCancelledPreflightSettlesBeforeUncooperativeOperation() async throws {
        let stub = ApprovalOperationsStub()
        let release = TestGate<TransactionFeePreflightResult>()
        defer { release.resolve(.safe(Self.makeEstimate())) }
        let entered = expectation(description: "preflight entered")
        let returned = expectation(description: "preflight returned")
        let settled = expectation(description: "canceled caller settled")
        let coordinator = TransactionApprovalCoordinator(
            action: .init(testing: Self.makeReadyTransaction(), network: Self.makeNetwork()),
            operations: .init(prepare: stub.operations.prepare, preflight: { _, _ in
                entered.fulfill()
                let result = await release.wait()
                returned.fulfill()
                return result
            })
        )
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        let task = Task {
            let result = await coordinator.preflight(reservation)
            settled.fulfill()
            return result
        }
        await fulfillment(of: [entered], timeout: 2)
        task.cancel()
        await fulfillment(of: [settled], timeout: 2)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        release.resolve(.safe(Self.makeEstimate()))
        guard case .invalidated = await task.value else { return XCTFail("Cancellation must settle the waiter") }
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        XCTAssertNil(coordinator.snapshot.notice)
    }


    func testOperationCancellationErrorOffersRecoveryWithoutCancellingCaller() async {
        let stub = ApprovalOperationsStub()
        let coordinator = TransactionApprovalCoordinator(
            action: .init(testing: Self.makeReadyTransaction(), network: Self.makeNetwork()),
            operations: .init(prepare: stub.operations.prepare, preflight: { _, _ in
                throw CancellationError()
            })
        )
        await prepareToReady(coordinator, stub: stub)
        let task = startPreflight(coordinator)
        guard case .reviewRequired = await task.value else { return XCTFail("Operation failure must offer recovery") }
        XCTAssertEqual(coordinator.snapshot.phase, .failed)
        XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
        XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
        XCTAssertFalse(task.isCancelled)
        XCTAssertTrue(coordinator.retryPreparation())
    }


    func testCompletedPreflightInvalidationWinsBeforeCallerResumes() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        var didInvalidate = false
        coordinator.onSnapshot = { snapshot in
            guard snapshot.phase == .finished, !didInvalidate else { return }
            didInvalidate = true
            coordinator.invalidate()
        }
        let task = Task { await coordinator.preflight(reservation) }
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        let call = stub.preflightCalls[0]
        call.completion(.safe(Self.makeEstimate()))
        call.completion(.safe(Self.makeEstimate()))
        guard case .invalidated = await task.value else { return XCTFail("Invalidation must fence a finished preflight") }
        XCTAssertTrue(didInvalidate)
        let finishedGeneration = coordinator.snapshot.attemptID
        coordinator.invalidate()
        XCTAssertGreaterThan(coordinator.snapshot.attemptID, finishedGeneration)
    }


    func testSafePreflightRequiresNewFeeEvidenceBeforeSigning() async throws {
        let network = Self.makeCatalogHintedNetwork()
        for estimate in [Self.makeUnknownEstimate(), GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 10)] {
            let stub = ApprovalOperationsStub()
            let coordinator = makeCoordinator(transaction: Self.makeReadyTransaction(gasPrice: 150), network: network, stub: stub)
            coordinator.startPreparation(forceGasCheck: false)
            let preparation = try XCTUnwrap(stub.preparationCalls.last)
            preparation.onFeeEstimate(Self.makeEstimate())
            preparation.ready()
            await waitForSnapshot(coordinator) { $0.phase == .ready }
            let preflight = startPreflight(coordinator)
            await waitForCalls(stub, .preflight, count: 1)
            try XCTUnwrap(stub.preflightCalls.first).completion(.safe(estimate))
            guard case .reviewRequired = await preflight.value else {
                return XCTFail("A safe result without a fee observation must return to review")
            }
            XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
            XCTAssertFalse(coordinator.snapshot.hasVerifiedFeeEstimate)
            XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
            XCTAssertNil(coordinator.reserveForPreflight())
        }
    }


    func testPreparationUnknownEstimateAfterEIP1559EstimateKeepsBaseFees() async {
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let network = Self.makeCatalogHintedNetwork()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 150),
            network: network,
            stub: stub,
            recorder: recorder
        )
        coordinator.startPreparation(forceGasCheck: false)
        let call = stub.preparationCalls.last!


        call.onFeeEstimate(Self.makeEstimate())
        call.onFeeEstimate(Self.makeUnknownEstimate())

        await waitForSnapshot(coordinator) { _ in recorder.snapshots.filter(\.hasVerifiedFeeEstimate).count == 2 }
        XCTAssertEqual(recorder.snapshots.filter(\.hasVerifiedFeeEstimate).count, 2)
        await waitForSnapshot(coordinator) { ($0.transaction.currentBaseFeePerGas) == (90) }
        XCTAssertEqual(
            coordinator.snapshot.transaction.currentBaseFeePerGas,
            90
        )
        await waitForSnapshot(coordinator) { ($0.transaction.nextBaseFeePerGas) == (100) }
        XCTAssertEqual(
            coordinator.snapshot.transaction.nextBaseFeePerGas,
            100
        )
        call.ready()
        await waitForSnapshot(coordinator) { ($0.phase) == (.ready) }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        XCTAssertTrue(
            coordinator.snapshot.transaction.isReadyForApproval(on: network)
        )
    }


    func testPreflightSafeWithUnknownDataEstimateAdoptsObservedBaseFee()
        async throws
    {
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let network = Self.makeCatalogHintedNetwork()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 150, feeSource: .manual),
            network: network,
            stub: stub,
            recorder: recorder
        )
        coordinator.startPreparation(forceGasCheck: false)
        let call = stub.preparationCalls.last!

        call.onFeeEstimate(Self.makeEstimate())
        call.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        let preflightTask = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count > 0)
        let preflight = try XCTUnwrap(stub.preflightCalls.first)

        preflight.completion(
            .safe(Self.makeUnknownEstimate(currentBaseFee: 120))
        )

        guard case .approved(let completed) = await preflightTask.value else {
            return XCTFail("Expected a completed transaction")
        }
        XCTAssertEqual(completed.transaction.currentBaseFeePerGas, 120)
        XCTAssertNil(completed.transaction.nextBaseFeePerGas)
        XCTAssertTrue(completed.transaction.isReadyForApproval(on: network))
    }


    func testPreparationLegacyEstimateClearsBaseFees() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 150),
            stub: stub
        )
        coordinator.startPreparation(forceGasCheck: false)
        let call = stub.preparationCalls.last!


        call.onFeeEstimate(Self.makeEstimate())
        await waitForSnapshot(coordinator) {
            $0.transaction.currentBaseFeePerGas == 90 && $0.transaction.nextBaseFeePerGas == 100
        }
        XCTAssertEqual(coordinator.snapshot.transaction.currentBaseFeePerGas, 90)
        XCTAssertEqual(coordinator.snapshot.transaction.nextBaseFeePerGas, 100)

        call.onFeeEstimate(Self.makeLegacyEstimate())
        await waitForSnapshot(coordinator) {
            $0.transaction.currentBaseFeePerGas == nil && $0.transaction.nextBaseFeePerGas == nil
        }

        XCTAssertNil(
            coordinator.snapshot.transaction.currentBaseFeePerGas
        )
        XCTAssertNil(coordinator.snapshot.transaction.nextBaseFeePerGas)
    }


    func testChangedPendingNonceRequiresANewApproval() async throws {
        let stub = ApprovalOperationsStub()
        var transaction = Self.makeReadyTransaction()
        transaction.nonce = nil
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        coordinator.startPreparation(forceGasCheck: false)
        let preparation = try XCTUnwrap(stub.preparationCalls.first)
        preparation.yield(.nonce("0x1"))
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }

        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        let original = Task { await coordinator.preflight(reservation) }
        await waitForCalls(stub, .preflight, count: 1)
        let call = try XCTUnwrap(stub.preflightCalls.first)
        XCTAssertTrue(call.transaction.nonceIsAutomatic)
        call.completion(.nonceChanged(16, Self.makeLegacyEstimate()))
        guard case .reviewRequired = await original.value else { return XCTFail("A changed nonce must return to review") }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        XCTAssertEqual(coordinator.snapshot.notice, .nonceChanged(16))
        XCTAssertEqual(coordinator.snapshot.transaction.nonce, "0x10")
        XCTAssertEqual(coordinator.snapshot.suggestedNonce, "16")
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, transaction.preparedFee)
        guard case .invalidated = await coordinator.preflight(reservation) else { return XCTFail("Old approval accepted a different nonce") }

        let fresh = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 2)
        let retry = try XCTUnwrap(stub.preflightCalls.last)
        XCTAssertEqual(retry.transaction.nonce, "0x10")
        XCTAssertTrue(retry.transaction.nonceIsAutomatic)
        retry.completion(.safe(Self.makeLegacyEstimate()))
        guard case .approved(let approved) = await fresh.value else { return XCTFail("Expected approval after a fresh review") }
        XCTAssertEqual(approved.transaction.nonce, "0x10")
    }

    func testManualNonceChangeRequiresFreshWalletGasWithoutForcingPreparation() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.gas = "0xc350"
        transaction.setSuggestedNonce("0x01")
        transaction.estimatedGasLimit = "0x5208"
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        await prepareToReady(coordinator, stub: stub)

        XCTAssertTrue(coordinator.apply(edits: .init(nonce: 1)))
        XCTAssertEqual(coordinator.snapshot.transaction.estimatedGasLimit, "0x5208")
        await prepareToReady(coordinator, stub: stub)
        XCTAssertFalse(try XCTUnwrap(stub.preparationCalls.last).forceGasCheck)

        XCTAssertTrue(coordinator.apply(edits: .init(nonce: 2)))
        coordinator.startPreparation(forceGasCheck: false)
        let call = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertTrue(call.forceGasCheck)
        XCTAssertNil(call.transaction.estimatedGasLimit)
        XCTAssertEqual(call.transaction.gas, "0xc350")
        XCTAssertFalse(call.transaction.isReadyForApproval(on: Self.makeNetwork()))
        call.yield(.gasLimit("0xa000"))
        call.ready()
        await waitForSnapshot(coordinator) { $0.canApprove }
        XCTAssertEqual(coordinator.snapshot.transaction.gas, "0xa000")
        XCTAssertEqual(coordinator.snapshot.transaction.manualNonceDecimalString, "2")
    }

    func testChangedNonceGasAndFeesArePublishedForOneFreshApproval() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.gas = nil
        transaction.setSuggestedNonce("0x1")
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        coordinator.startPreparation(forceGasCheck: false)
        let prep = try XCTUnwrap(stub.preparationCalls.first)
        prep.yield(.gasLimit("0x5208"))
        prep.ready()
        await waitForSnapshot(coordinator) { $0.canApprove }
        let first = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        let fee = TransactionFeeUpdate(preparedFee: .legacy(gasPrice: 20), provenance: .init(gasPrice: .automatic))
        stub.preflightCalls[0].completion(.nonceChanged(2, Self.makeLegacyEstimate(), estimatedGasLimit: "0xa000", feeUpdate: fee))
        guard case .reviewRequired = await first.value else { return XCTFail("Expected fresh consent") }
        XCTAssertEqual(coordinator.snapshot.notice, .nonceChanged(2, feesUpdated: true))
        XCTAssertEqual(coordinator.snapshot.transaction.estimatedGasLimit, "0xa000")
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, fee.preparedFee)
        let second = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 2)
        stub.preflightCalls[1].completion(.safe(Self.makeLegacyEstimate()))
        guard case .approved(let signed) = await second.value else { return XCTFail("Expected fresh review to approve") }
        XCTAssertEqual(signed.transaction.nonce, "0x2")
        XCTAssertEqual(signed.transaction.gas, "0xa000")
        XCTAssertEqual(signed.transaction.preparedFee, fee.preparedFee)
    }

    func testGasRefreshFailureDiscardsStaleEstimateAndRetriesWithTheOriginalCap() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.gas = "0xc350"
        transaction.setSuggestedNonce("0x1")
        transaction.estimatedGasLimit = "0x5208"
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        await prepareToReady(coordinator, stub: stub)
        let first = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        stub.preflightCalls[0].completion(.nonceChanged(2, Self.makeLegacyEstimate()))
        guard case .reviewRequired = await first.value else { return XCTFail("Gas refresh failed") }
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.gasEstimationFailed))
        XCTAssertNil(coordinator.snapshot.transaction.estimatedGasLimit)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertTrue(coordinator.retryPreparation())
        let retry = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertTrue(retry.forceGasCheck)
        XCTAssertEqual(retry.transaction.gas, "0xc350")
        XCTAssertNil(retry.transaction.nonce)
        XCTAssertNil(coordinator.snapshot.suggestedNonce)
        retry.yield(.nonce("0x3"))
        retry.yield(.gasLimit("0xa000"))
        retry.ready()
        await waitForSnapshot(coordinator) { $0.canApprove }
        XCTAssertEqual(coordinator.snapshot.transaction.gas, "0xa000")
        XCTAssertEqual(coordinator.snapshot.transaction.nonce, "0x3")
    }

    func testInitialGasEstimationFailureRefetchesAutomaticNonceOnRetry() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.nonce = nil
        transaction.gas = nil
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        coordinator.startPreparation(forceGasCheck: false)
        let first = try XCTUnwrap(stub.preparationCalls.first)
        first.yield(.nonce("0x1"))
        first.fail(.gasEstimationFailed)
        await waitForSnapshot(coordinator) { $0.canRetryPreparation }
        XCTAssertTrue(coordinator.retryPreparation())
        let retry = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertNil(retry.transaction.nonce)
        retry.yield(.nonce("0x2"))
        retry.yield(.gasLimit("0x5208"))
        retry.ready()
        await waitForSnapshot(coordinator) { $0.canApprove }
        XCTAssertEqual(coordinator.snapshot.suggestedNonce, "2")
    }

    func testUnavailablePendingNonceIsRefetchedOnRetry() async throws {
        var transaction = Self.makeReadyTransaction()
        transaction.setSuggestedNonce("0x2")
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        await prepareToReady(coordinator, stub: stub)
        let task = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        let call = try XCTUnwrap(stub.preflightCalls.first)
        call.completion(.nonceUnavailable(Self.makeLegacyEstimate()))
        guard case .reviewRequired = await task.value else { return XCTFail("An unverified nonce must stop approval") }
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertEqual(coordinator.snapshot.phase, .failed)
        XCTAssertNil(coordinator.snapshot.transaction.nonce)
        XCTAssertNil(coordinator.snapshot.suggestedNonce)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertTrue(coordinator.retryPreparation())
        let failedLookup = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertNil(failedLookup.transaction.nonce)
        XCTAssertNil(coordinator.reserveForPreflight())
        failedLookup.fail(.nonceUnavailable)
        await waitForSnapshot(coordinator) { $0.canRetryPreparation }
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertNil(coordinator.snapshot.transaction.nonce)
        XCTAssertNil(coordinator.reserveForPreflight())

        XCTAssertTrue(coordinator.retryPreparation())
        let retry = try XCTUnwrap(stub.preparationCalls.last)
        XCTAssertNil(retry.transaction.nonce)
        retry.yield(.nonce("0x3"))
        retry.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertFalse(coordinator.snapshot.canRetryPreparation)
        XCTAssertNil(coordinator.snapshot.notice)
        XCTAssertEqual(stub.preflightCalls.count, 1)
        XCTAssertEqual(coordinator.snapshot.transaction.nonce, "0x3")
        XCTAssertEqual(coordinator.snapshot.suggestedNonce, "3")
        XCTAssertTrue(coordinator.snapshot.transaction.nonceIsAutomatic)
    }

    func testNonceRecoveryAlsoRequiresAUsableFeeWhenTheQuoteExpired() async throws {
        var transaction = Self.makeReadyTransaction(feeSource: .dapp)
        transaction.setSuggestedNonce("0x2")
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        defer { coordinator.invalidate() }
        let freshFee = Self.makeLegacyEstimate()
        await prepareToReady(coordinator, stub: stub, estimate: freshFee)
        let task = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        var expired = Self.makeUnknownEstimate()
        expired.lookupWasTimely = false
        try XCTUnwrap(stub.preflightCalls.first).completion(.nonceUnavailable(expired))
        guard case .reviewRequired = await task.value else { return XCTFail("Expected nonce recovery") }
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertNil(coordinator.snapshot.transaction.nonce)

        XCTAssertTrue(coordinator.retryPreparation())
        let missingFee = try XCTUnwrap(stub.preparationCalls.last)
        missingFee.yield(.nonce("0x3"))
        missingFee.onFeeEstimate(Self.makeUnknownEstimate())
        missingFee.ready()
        await waitForSnapshot(coordinator) { $0.phase != .preparing }
        guard coordinator.snapshot.phase == .failed else { return XCTFail("A fresh nonce alone must not enable approval") }
        XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
        XCTAssertEqual(coordinator.snapshot.suggestedNonce, "3")
        XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertNil(coordinator.reserveForPreflight())
        XCTAssertEqual(stub.preflightCalls.count, 1)

        XCTAssertTrue(coordinator.retryPreparation())
        let recovered = try XCTUnwrap(stub.preparationCalls.last)
        recovered.onFeeEstimate(freshFee)
        recovered.ready()
        await waitForSnapshot(coordinator) { $0.phase != .preparing }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertEqual(coordinator.snapshot.transaction.nonce, "0x3")
        XCTAssertNil(coordinator.snapshot.notice)
        XCTAssertNotNil(coordinator.reserveForPreflight())
        XCTAssertEqual(stub.preflightCalls.count, 1)
    }

    func testWalletManagedUpdateRequiresFreshExplicitApprovalWithoutAcknowledgment() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let first = try XCTUnwrap(coordinator.reserveForPreflight())
        let task = Task { await coordinator.preflight(first) }
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        var updated = stub.preflightCalls[0].transaction
        updated.replacePreparedFee(.legacy(gasPrice: 200), provenance: .init(gasPrice: .automatic))
        stub.preflightCalls[0].completion(.walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), Self.makeEstimate()))
        guard case .reviewRequired = await task.value else { return XCTFail("Changed fees must return to review") }
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        XCTAssertEqual(coordinator.snapshot.notice, .feesUpdated)
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, updated.preparedFee)
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertFalse(coordinator.snapshot.canRetryPreparation)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertEqual(stub.preflightCalls.count, 1)
        guard case .invalidated = await coordinator.preflight(first) else { return XCTFail("The previous approval cannot accept changed fees") }
        let released = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertTrue(coordinator.releaseReservation(released))
        XCTAssertEqual(coordinator.snapshot.notice, .feesUpdated)
        XCTAssertTrue(coordinator.snapshot.canApprove)
        let second = try XCTUnwrap(coordinator.reserveForPreflight())
        XCTAssertNotEqual(first, second)
        let retry = Task { await coordinator.preflight(second) }
        await waitForCalls(stub, .preflight, count: 2)
        XCTAssertTrue(stub.preflightCalls.count == 2)
        XCTAssertEqual(stub.preflightCalls[1].transaction.preparedFee, updated.preparedFee)
        stub.preflightCalls[1].completion(.safe(Self.makeEstimate()))
        guard case .approved = await retry.value else { return XCTFail("Expected explicit fresh approval") }
        XCTAssertNil(coordinator.snapshot.notice)
    }


    func testUnsafePreflightOffersInlineEditingAndInvalidatesReservation() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        let task = Task { await coordinator.preflight(reservation) }
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        let call = stub.preflightCalls[0]
        call.completion(.userControlledUnsafe(Self.makeEstimate()))
        guard case .reviewRequired = await task.value else { return XCTFail("Expected fee correction") }
        XCTAssertEqual(coordinator.snapshot.notice, .unsafeFees)
        XCTAssertEqual(coordinator.snapshot.phase, .editing)
        XCTAssertGreaterThan(coordinator.snapshot.attemptID, reservation.attemptID)
        XCTAssertTrue(coordinator.snapshot.canEdit)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertFalse(coordinator.snapshot.canRetryPreparation)
    }


    func testUnavailablePreflightOffersInlineRetryWithoutApproval() async throws {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        await prepareToReady(coordinator, stub: stub)
        XCTAssertTrue(coordinator.snapshot.canEdit)
        XCTAssertTrue(coordinator.snapshot.canApprove)
        let task = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        XCTAssertTrue(stub.preflightCalls.count == 1)
        let call = stub.preflightCalls[0]
        call.completion(.unavailable(Self.makeUnknownEstimate()))
        guard case .reviewRequired = await task.value else { return XCTFail("Expected retryable fee failure") }
        XCTAssertEqual(coordinator.snapshot.phase, .failed)
        XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
        XCTAssertFalse(coordinator.snapshot.canApprove)
        XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
        let incomplete = GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 10)
        var expired = Self.makeLegacyEstimate()
        expired.lookupWasTimely = false
        for estimate in [nil, incomplete, expired] {
            XCTAssertTrue(coordinator.retryPreparation())
            let preparation = try XCTUnwrap(stub.preparationCalls.last)
            XCTAssertFalse(preparation.forceGasCheck)
            if let estimate { preparation.onFeeEstimate(estimate) }
            preparation.ready()
            await waitForSnapshot(coordinator) { $0.phase == .failed }
            XCTAssertEqual(coordinator.snapshot.notice, .feesUnavailable)
            XCTAssertTrue(coordinator.snapshot.canRetryPreparation)
            XCTAssertFalse(coordinator.snapshot.canApprove)
            XCTAssertNil(coordinator.reserveForPreflight())
        }
        XCTAssertTrue(coordinator.retryPreparation())
        let preparation = try XCTUnwrap(stub.preparationCalls.last)
        preparation.onFeeEstimate(Self.makeLegacyEstimate())
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        XCTAssertTrue(coordinator.snapshot.canApprove)
        XCTAssertFalse(coordinator.snapshot.canRetryPreparation)
        XCTAssertNil(coordinator.snapshot.notice)
        XCTAssertEqual(stub.preflightCalls.count, 1)

        let freshApproval = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 2)
        try XCTUnwrap(stub.preflightCalls.last).completion(.safe(Self.makeLegacyEstimate()))
        guard case .approved = await freshApproval.value else { return XCTFail("Expected fresh approval") }
    }

    func testLateUnsafeFeeQuoteKeepsRetryAndReviewedFeesUntilATimelyQuoteRequiresEditing() async throws {
        let transaction = Self.makeReadyTransaction(gasPrice: 10, feeSource: .manual)
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        await prepareToReady(coordinator, stub: stub)
        let reviewed = coordinator.snapshot
        let fresh = Self.makeEstimate()
        var late = fresh
        late.lookupWasTimely = false

        let preflight = startPreflight(coordinator)
        await waitForCalls(stub, .preflight, count: 1)
        try XCTUnwrap(stub.preflightCalls.first).completion(.unavailable(late))
        guard case .reviewRequired = await preflight.value else { return XCTFail("Expected retryable fees") }
        XCTAssertNil(coordinator.snapshot.latestWalletSuggestedFee)
        XCTAssertEqual(coordinator.snapshot.hasGasSpeedInfo, reviewed.hasGasSpeedInfo)

        XCTAssertTrue(coordinator.retryPreparation())
        let slowRetry = try XCTUnwrap(stub.preparationCalls.last)
        slowRetry.onFeeEstimate(late)
        slowRetry.yield(.resolvedFee(.init(preparedFee: .legacy(gasPrice: 999), provenance: .init(gasPrice: .automatic))))
        slowRetry.fail(.unsafeFees)
        await waitForSnapshot(coordinator) { $0.phase == .failed }
        let failed = coordinator.snapshot
        XCTAssertEqual(failed.notice, .feesUnavailable)
        XCTAssertTrue(failed.canRetryPreparation)
        XCTAssertTrue(failed.canEdit)
        XCTAssertFalse(failed.canApprove)
        XCTAssertNil(coordinator.reserveForPreflight())
        XCTAssertEqual(failed.transaction.preparedFee, reviewed.transaction.preparedFee)
        XCTAssertEqual(failed.transaction.feeProvenance, reviewed.transaction.feeProvenance)
        XCTAssertEqual(failed.transaction.currentBaseFeePerGas, reviewed.transaction.currentBaseFeePerGas)
        XCTAssertEqual(failed.transaction.nextBaseFeePerGas, reviewed.transaction.nextBaseFeePerGas)
        XCTAssertEqual(failed.hasGasSpeedInfo, reviewed.hasGasSpeedInfo)
        XCTAssertNil(failed.latestWalletSuggestedFee)
        XCTAssertEqual(stub.preflightCalls.count, 1)

        XCTAssertTrue(coordinator.retryPreparation())
        let timelyRetry = try XCTUnwrap(stub.preparationCalls.last)
        timelyRetry.onFeeEstimate(fresh)
        timelyRetry.fail(.unsafeFees)
        await waitForSnapshot(coordinator) { $0.phase == .failed }
        let unsafe = coordinator.snapshot
        XCTAssertEqual(unsafe.notice, .preparationFailed(.unsafeFees))
        XCTAssertTrue(unsafe.canEdit)
        XCTAssertFalse(unsafe.canRetryPreparation)
        XCTAssertFalse(unsafe.canApprove)
        XCTAssertEqual(unsafe.latestWalletSuggestedFee, fresh.suggestedFee(for: transaction.feeIntent))
        XCTAssertEqual(unsafe.transaction.preparedFee, reviewed.transaction.preparedFee)
        XCTAssertEqual(stub.preflightCalls.count, 1)
    }


    func testSpeedChangesPreserveAnOutstandingForcedGasCheckUntilPreparationSucceeds() async throws {
        for (failFirst, interactive) in [(false, true), (true, false)] {
            var transaction = Self.makeAutomaticIntentTransaction()
            transaction.nonce = "0x7"
            transaction.gas = "0xc350"
            let stub = ApprovalOperationsStub()
            let coordinator = TransactionApprovalCoordinator(action: .init(testing: transaction, network: Self.makeNetwork()),
                operations: stub.operations)
            defer { coordinator.invalidate() }
            coordinator.startPreparation(forceGasCheck: true)
            let first = try XCTUnwrap(stub.preparationCalls.first)
            first.onFeeEstimate(Self.makeEstimate())
            await waitForSnapshot(coordinator) { $0.hasGasSpeedInfo && $0.hasVerifiedFeeEstimate }
            if failFirst {
                first.fail(.gasEstimationFailed)
                await waitForSnapshot(coordinator) { $0.phase == .failed }
            }
            if interactive { coordinator.beginSliderInteraction() }
            XCTAssertTrue(coordinator.setFeeForSpeed(value: 150))
            if interactive { XCTAssertTrue(coordinator.endSliderInteraction()) }
            XCTAssertEqual(stub.preparationCalls.count, 2)
            let replacement = try XCTUnwrap(stub.preparationCalls.last)
            XCTAssertTrue(replacement.forceGasCheck)
            XCTAssertEqual(replacement.transaction.nonce, "0x7")
            XCTAssertNil(coordinator.reserveForPreflight())

            replacement.onFeeEstimate(Self.makeEstimate())
            replacement.yield(.gasLimit("0xa000"))
            replacement.ready()
            await waitForSnapshot(coordinator) { $0.canApprove }
            XCTAssertEqual(coordinator.snapshot.transaction.gas, "0xa000")
            XCTAssertTrue(coordinator.setFeeForSpeed(value: 0))
            XCTAssertEqual(stub.preparationCalls.count, 3)
            XCTAssertFalse(try XCTUnwrap(stub.preparationCalls.last).forceGasCheck)
        }
    }

    func testSliderMutationsCoalesceAndNoninteractiveMutationRestarts() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: Self.makeReadyTransaction(gasPrice: 120), stub: stub)
        await prepareToReady(coordinator, stub: stub, estimate: Self.makeEstimate())
        let readyAttempt = coordinator.snapshot.attemptID

        coordinator.beginSliderInteraction()
        coordinator.beginSliderInteraction()
        XCTAssertTrue(
            coordinator.setFeeForSpeed(value: 100)
        )
        let editingAttempt = coordinator.snapshot.attemptID
        XCTAssertEqual(editingAttempt, readyAttempt + 1)
        XCTAssertTrue(
            coordinator.setFeeForSpeed(value: 50)
        )
        await waitForSnapshot(coordinator) { ($0.attemptID) == (editingAttempt) }
        XCTAssertEqual(coordinator.snapshot.attemptID, editingAttempt)
        XCTAssertTrue(coordinator.endSliderInteraction())
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertFalse(coordinator.endSliderInteraction())

        stub.preparationCalls[1].ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        XCTAssertTrue(
            coordinator.setFeeForSpeed(value: 0)
        )
        await waitForCalls(stub, .preparation, count: 3)
        XCTAssertTrue((stub.preparationCalls.count) == (3))
        XCTAssertEqual(stub.preparationCalls.count, 3)
        await waitForSnapshot(coordinator) { ($0.phase) == (.preparing) }
        XCTAssertEqual(coordinator.snapshot.phase, .preparing)
    }


    func testCancelledSliderEndConsumesPendingMutationWithoutRestart() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: Self.makeReadyTransaction(gasPrice: 120), stub: stub)
        await prepareToReady(coordinator, stub: stub, estimate: Self.makeEstimate())

        coordinator.beginSliderInteraction()
        XCTAssertTrue(
            coordinator.setFeeForSpeed(value: 100)
        )
        XCTAssertTrue(
            coordinator.endSliderInteraction(cancelled: true)
        )
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue((stub.preparationCalls.count) == (1))
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertFalse(coordinator.endSliderInteraction())
        await waitForSnapshot(coordinator) { ($0.phase) == (.editing) }
        XCTAssertEqual(coordinator.snapshot.phase, .editing)
    }


    func testQuantizedSliderMovePublishesPositionWithoutChangingFeeOrRestarting() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 101),
            stub: stub
        )
        let info = GasPriceInfo(recommendedPriorityFee: 1, highPriorityFee: 2)
        await prepareToReady(coordinator, stub: stub, estimate: .init(info: info, nextBaseFee: 100))
        coordinator.beginSliderInteraction()
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 50))
        XCTAssertTrue(coordinator.endSliderInteraction())
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count == 2)
        let preparation = stub.preparationCalls[1]
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }

        let selected = coordinator.snapshot
        var displayedSnapshot = selected
        var publishedPositions = [Double]()
        coordinator.onSnapshot = { snapshot in
            displayedSnapshot = snapshot
            publishedPositions.append(snapshot.gasSliderPosition)
        }
        coordinator.beginSliderInteraction()

        XCTAssertFalse(coordinator.setFeeForSpeed(value: 60))
        XCTAssertFalse(coordinator.endSliderInteraction())

        XCTAssertEqual(publishedPositions, [60])
        XCTAssertEqual(displayedSnapshot.gasSliderPosition, 60)
        XCTAssertEqual(displayedSnapshot.transaction.id, selected.transaction.id)
        XCTAssertEqual(displayedSnapshot.transaction.preparedFee, selected.transaction.preparedFee)
        XCTAssertEqual(displayedSnapshot.transaction.feeProvenance, selected.transaction.feeProvenance)
        XCTAssertEqual(displayedSnapshot.phase, .ready)
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertFalse(coordinator.setFeeForSpeed(value: 60))
        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(publishedPositions, [60])
        XCTAssertEqual(stub.preparationCalls.count, 2)
    }


    func testSliderWithoutMovementAppliesPendingQuoteAndPublishesWithoutRestart() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(transaction: Self.makeReadyTransaction(gasPrice: 120), stub: stub)
        let firstQuote = expectation(description: "initial quote received")
        let secondQuote = expectation(description: "pending quote received")
        var quoteCount = 0
        coordinator.onSnapshot = { snapshot in
            if snapshot.hasVerifiedFeeEstimate {
                quoteCount += 1
                (quoteCount == 1 ? firstQuote : secondQuote).fulfill()
            }
        }
        coordinator.startPreparation(forceGasCheck: false)
        let preparation = stub.preparationCalls[0]
        preparation.onFeeEstimate(Self.makeEstimate())
        await fulfillment(of: [firstQuote], timeout: 2)
        let transaction = coordinator.snapshot.transaction
        let initialPosition = coordinator.snapshot.gasSliderPosition
        let newInfo = GasPriceInfo(recommendedPriorityFee: 100, highPriorityFee: 200)
        coordinator.beginSliderInteraction()
        preparation.onFeeEstimate(.init(info: newInfo, nextBaseFee: 100))
        await fulfillment(of: [secondQuote], timeout: 2)
        XCTAssertEqual(coordinator.snapshot.gasSliderPosition, initialPosition)
        var publishedPositions = [Double]()
        coordinator.onSnapshot = { snapshot in
            publishedPositions.append(snapshot.gasSliderPosition)
        }
        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(publishedPositions, [transaction.currentFeeInRelationTo(info: newInfo)])
        XCTAssertEqual(coordinator.snapshot.transaction.id, transaction.id)
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, transaction.preparedFee)
        XCTAssertEqual(coordinator.snapshot.transaction.feeProvenance, transaction.feeProvenance)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertFalse(coordinator.endSliderInteraction())
        XCTAssertEqual(publishedPositions.count, 1)
    }


    func testOneShotSpeedKeepsSelectedPositionThroughSynchronousPreparation() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 101),
            stub: stub
        )
        let initialInfo = GasPriceInfo(recommendedPriorityFee: 1, highPriorityFee: 2)
        await prepareToReady(
            coordinator,
            stub: stub,
            estimate: .init(info: initialInfo, nextBaseFee: 100)
        )
        let newInfo = GasPriceInfo(recommendedPriorityFee: 100, highPriorityFee: 200)
        stub.synchronousPreparation = { preparation in

            preparation.onFeeEstimate(.init(info: newInfo, nextBaseFee: 100))
            preparation.ready()
        }
        var positionsDuringPreparation = [Double]()
        coordinator.onSnapshot = { snapshot in
            positionsDuringPreparation.append(snapshot.gasSliderPosition)
        }

        XCTAssertTrue(coordinator.setFeeForSpeed(value: 50))

        await waitForSnapshot(coordinator) { ($0.phase) == (.ready) }
        XCTAssertFalse(positionsDuringPreparation.isEmpty)
        XCTAssertTrue(positionsDuringPreparation.allSatisfy { $0 == 50 })
        XCTAssertEqual(coordinator.snapshot.phase, .ready)
        await waitForSnapshot(coordinator) { ($0.transaction.preparedFee) == (.legacy(gasPrice: 101)) }
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, .legacy(gasPrice: 101))
        await waitForSnapshot(coordinator) { ($0.transaction.feeProvenance.gasPrice) == (.slider) }
        XCTAssertEqual(coordinator.snapshot.transaction.feeProvenance.gasPrice, .slider)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        coordinator.onSnapshot = { _ in }
        XCTAssertFalse(coordinator.endSliderInteraction())
        await waitForSnapshot(coordinator) { ($0.gasSliderPosition) == ($0.transaction.currentFeeInRelationTo(info: newInfo)) }
        XCTAssertEqual(
            coordinator.snapshot.gasSliderPosition,
            coordinator.snapshot.transaction.currentFeeInRelationTo(info: newInfo)
        )
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 100))
        await waitForSnapshot(coordinator) { ($0.speedPriorityFeePerGas) == (100) }
        XCTAssertEqual(coordinator.snapshot.speedPriorityFeePerGas, 100)
        coordinator.endSliderInteraction()
        await waitForCalls(stub, .preparation, count: 3)
        XCTAssertTrue((stub.preparationCalls.count) == (3))
        XCTAssertEqual(stub.preparationCalls.count, 3)
    }


    func testDragReleaseAcceptsSynchronousQuoteBeforeTheNextGesture() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 120),
            stub: stub
        )
        await prepareToReady(coordinator, stub: stub, estimate: Self.makeEstimate())
        coordinator.beginSliderInteraction()
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 50))
        let selectedFee = coordinator.snapshot.transaction.preparedFee
        let newInfo = GasPriceInfo(recommendedPriorityFee: 100, highPriorityFee: 200)
        stub.synchronousPreparation = { preparation in

            preparation.onFeeEstimate(.init(info: newInfo, nextBaseFee: 100))
            preparation.ready()
        }

        XCTAssertTrue(coordinator.endSliderInteraction())

        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        await waitForSnapshot(coordinator) { ($0.transaction.preparedFee) == (selectedFee) }
        XCTAssertEqual(coordinator.snapshot.transaction.preparedFee, selectedFee)
        await waitForSnapshot(coordinator) { ($0.gasSliderPosition) == ($0.transaction.currentFeeInRelationTo(info: newInfo)) }
        XCTAssertEqual(
            coordinator.snapshot.gasSliderPosition,
            coordinator.snapshot.transaction.currentFeeInRelationTo(info: newInfo)
        )
        coordinator.beginSliderInteraction()
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 100))
        await waitForSnapshot(coordinator) { ($0.speedPriorityFeePerGas) == (100) }
        XCTAssertEqual(coordinator.snapshot.speedPriorityFeePerGas, 100)
        XCTAssertTrue(coordinator.endSliderInteraction())
        await waitForCalls(stub, .preparation, count: 3)
        XCTAssertTrue((stub.preparationCalls.count) == (3))
        XCTAssertEqual(stub.preparationCalls.count, 3)
    }


    func testManualEditsPublishUpdatedFallbackBeforeDeferredPreparation() async {
        let stub = ApprovalOperationsStub()
        var transaction = Self.makeReadyTransaction(gasPrice: 120)
        transaction.currentBaseFeePerGas = 100
        let coordinator = makeCoordinator(transaction: transaction, stub: stub)
        await prepareToReady(coordinator, stub: stub)
        var positions = [Double]()
        coordinator.onSnapshot = { snapshot in
            XCTAssertEqual(snapshot.transaction.preparedFee, .legacy(gasPrice: 140))
            XCTAssertEqual(snapshot.speedPriorityFeePerGas, 40)
            positions.append(snapshot.gasSliderPosition)
        }

        XCTAssertTrue(coordinator.apply(edits: .init(gasPrice: 140)))

        XCTAssertEqual(positions, [GasSpeedConfiguration.recommendedSliderPosition])
        await waitForSnapshot(coordinator) { ($0.phase) == (.editing) }
        XCTAssertEqual(coordinator.snapshot.phase, .editing)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue((stub.preparationCalls.count) == (1))
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertFalse(coordinator.apply(edits: .init()))
        XCTAssertEqual(positions.count, 1)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue((stub.preparationCalls.count) == (1))
        XCTAssertEqual(stub.preparationCalls.count, 1)
        coordinator.onSnapshot = { _ in }
        coordinator.startPreparation(forceGasCheck: true)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count > 1 && (stub.preparationCalls[1].forceGasCheck))
        XCTAssertTrue(stub.preparationCalls[1].forceGasCheck)
    }


    func testNonceOnlyEditsPreserveSelectedSliderPositionAndProvenance() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(gasPrice: 101),
            stub: stub
        )
        let info = GasPriceInfo(recommendedPriorityFee: 1, highPriorityFee: 2)
        await prepareToReady(coordinator, stub: stub, estimate: .init(info: info, nextBaseFee: 100))
        coordinator.beginSliderInteraction()
        XCTAssertTrue(coordinator.setFeeForSpeed(value: 50))
        coordinator.endSliderInteraction()
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count > 1)
        let preparation = stub.preparationCalls[1]
        preparation.ready()
        await waitForSnapshot(coordinator) { $0.phase == .ready }
        let provenance = coordinator.snapshot.transaction.feeProvenance

        XCTAssertTrue(coordinator.apply(edits: .init(nonce: 1)))

        await waitForSnapshot(coordinator) { ($0.transaction.decimalNonceString) == ("1") }
        XCTAssertEqual(coordinator.snapshot.transaction.decimalNonceString, "1")
        await waitForSnapshot(coordinator) { ($0.transaction.feeProvenance) == (provenance) }
        XCTAssertEqual(coordinator.snapshot.transaction.feeProvenance, provenance)
        await waitForSnapshot(coordinator) { ($0.gasSliderPosition) == (50) }
        XCTAssertEqual(coordinator.snapshot.gasSliderPosition, 50)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
    }


    func testFailedAutomaticFeePreparationUnlocksManualFeeEditingAndRestart() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(
            transaction: Self.makeAutomaticIntentTransaction(),
            stub: stub
        )
        coordinator.startPreparation(forceGasCheck: false)
        await waitForCalls(stub, .preparation, count: 1)
        XCTAssertTrue(stub.preparationCalls.count > 0)
        let first = stub.preparationCalls[0]

        first.fail(.gasPriceUnavailable)

        await waitForSnapshot(coordinator) { ($0.phase) == (.failed) }
        XCTAssertEqual(coordinator.snapshot.phase, .failed)
        await waitForSnapshot(coordinator) { $0.canEdit }
        XCTAssertTrue(coordinator.snapshot.canEdit)
        await waitForSnapshot(coordinator) { !($0.canApprove) }
        XCTAssertFalse(coordinator.snapshot.canApprove)

        XCTAssertTrue(
            coordinator.apply(
                edits: TransactionDraft.Edits(
                    preparedFee: .legacy(gasPrice: 123),
                    source: .manual,
                    replacementFeeProvenance:
                        TransactionFeeProvenance(gasPrice: .manual)
                )
            )
        )
        await waitForSnapshot(coordinator) { ($0.phase) == (.editing) }
        XCTAssertEqual(coordinator.snapshot.phase, .editing)
        XCTAssertTrue(!(first.cancellation.isCancelled))
        XCTAssertFalse(first.cancellation.isCancelled)

        coordinator.startPreparation(forceGasCheck: true)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue((stub.preparationCalls.count) == (2))
        XCTAssertEqual(stub.preparationCalls.count, 2)
        await waitForCalls(stub, .preparation, count: 2)
        XCTAssertTrue(stub.preparationCalls.count > 1)
        let second = stub.preparationCalls[1]
        XCTAssertTrue(second.forceGasCheck)
        XCTAssertEqual(
            second.transaction.preparedFee,
            .legacy(gasPrice: 123)
        )
        XCTAssertEqual(
            second.transaction.feeProvenance.gasPrice,
            .manual
        )
    }


    func testAutomaticIntentEditingUnlocksOnlyOnFailureWhileDappIntentStaysEditable() async {
        let automaticStub = ApprovalOperationsStub()
        let automaticCoordinator = makeCoordinator(
            transaction: Self.makeAutomaticIntentTransaction(),
            stub: automaticStub
        )
        XCTAssertFalse(automaticCoordinator.snapshot.canEdit)
        automaticCoordinator.startPreparation(forceGasCheck: false)
        XCTAssertEqual(
            automaticCoordinator.snapshot.phase,
            .preparing
        )
        XCTAssertFalse(automaticCoordinator.snapshot.canEdit)

        let dappStub = ApprovalOperationsStub()
        let dappCoordinator = makeCoordinator(
            transaction: Self.makeReadyTransaction(feeSource: .dapp),
            stub: dappStub
        )
        XCTAssertTrue(dappCoordinator.snapshot.canEdit)
        dappCoordinator.startPreparation(forceGasCheck: false)
        XCTAssertFalse(dappCoordinator.snapshot.canEdit)
        dappStub.preparationCalls[0].fail(.gasPriceUnavailable)
        await waitForSnapshot(dappCoordinator) { $0.phase == .failed }
        XCTAssertEqual(dappCoordinator.snapshot.phase, .failed)
        XCTAssertTrue(dappCoordinator.snapshot.canEdit)
    }


    func testUnsafeFeesPreparationFailureOffersInlineEditor() async {
        let stub = ApprovalOperationsStub()
        let coordinator = makeCoordinator(stub: stub)
        coordinator.startPreparation(forceGasCheck: false)
        stub.preparationCalls[0].fail(.unsafeFees)
        await waitForSnapshot(coordinator) { $0.phase == .failed }
        XCTAssertEqual(coordinator.snapshot.notice, .preparationFailed(.unsafeFees))
        XCTAssertTrue(coordinator.snapshot.canEdit)
        XCTAssertFalse(coordinator.snapshot.canRetryPreparation)
        XCTAssertFalse(coordinator.retryPreparation())
        XCTAssertTrue(coordinator.apply(edits: .init(gasPrice: 200)))
        XCTAssertNil(coordinator.snapshot.notice)
    }


    func testReservedTransactionRejectsLatePreparationAndMutation() async throws {
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let coordinator = makeCoordinator(stub: stub, recorder: recorder)
        await prepareToReady(coordinator, stub: stub)
        let preparation = stub.preparationCalls[0]
        let reservation = try XCTUnwrap(coordinator.reserveForPreflight())
        let transactionID = coordinator.snapshot.transaction.id
        let snapshotCount = recorder.snapshots.count
        await waitForCancellation(preparation.cancellation)
        var lateUpdate = preparation.transaction
        lateUpdate.interpretation = "Too late"
        preparation.yieldPreparedFields(lateUpdate)
        XCTAssertFalse(coordinator.apply(edits: TransactionDraft.Edits(nonce: 1)))
        coordinator.startPreparation(forceGasCheck: true)
        XCTAssertFalse(coordinator.retryPreparation())
        coordinator.beginSliderInteraction()
        XCTAssertFalse(coordinator.setFeeForSpeed(value: 50))
        XCTAssertNil(coordinator.snapshot.transaction.interpretation)
        XCTAssertEqual(coordinator.snapshot.phase, .reserved)
        XCTAssertEqual(coordinator.snapshot.transaction.id, transactionID)
        XCTAssertEqual(recorder.snapshots.count, snapshotCount)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertTrue(coordinator.releaseReservation(reservation))
    }


    func testStartPreparationAfterFinishIsNoOp() async {
        let stub = ApprovalOperationsStub()
        let recorder = ApprovalSnapshotRecorder()
        let coordinator = makeCoordinator(stub: stub, recorder: recorder)
        await prepareToReady(coordinator, stub: stub)
        coordinator.invalidate()
        let snapshotCount = recorder.snapshots.count
        coordinator.startPreparation(forceGasCheck: false)
        XCTAssertEqual(stub.preparationCalls.count, 1)
        XCTAssertEqual(coordinator.snapshot.phase, .finished)
        XCTAssertEqual(recorder.snapshots.count, snapshotCount)
    }

}

import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

@MainActor
final class PopupTransactionSession {

    private let coordinator: TransactionApprovalCoordinator
    private var contextTask: Task<Void, Never>?
    private(set) var balance: String?
    var onChange: () -> Void = {}

    init(
        action: SendTransactionAction,
        operations: TransactionApprovalOperations,
        monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        coordinator = TransactionApprovalCoordinator(
            action: action,
            operations: operations,
            monotonicClock: monotonicClock
        )
        coordinator.onSnapshot = { [weak self] _ in self?.onChange() }
    }

    isolated deinit { contextTask?.cancel() }

    var snapshot: TransactionApprovalSnapshot {
        return coordinator.snapshot
    }

    func start(forceGasCheck: Bool = false) {
        coordinator.startPreparation(forceGasCheck: forceGasCheck)
    }

    func loadContext(using load: @escaping @MainActor @Sendable () async -> String?) {
        contextTask?.cancel()
        contextTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let balance = await load()
            guard !Task.isCancelled else { return }
            self?.balance = balance
            self?.contextTask = nil
        }
    }

    func invalidate() {
        contextTask?.cancel()
        contextTask = nil
        coordinator.invalidate()
    }

    var reviewForApproval: ReviewedTransaction? { coordinator.reviewForApproval }

    func reserveForPreflight() -> TransactionApprovalReservation? {
        coordinator.reserveForPreflight()
    }

    @discardableResult
    func releaseReservation(_ reservation: TransactionApprovalReservation) -> Bool {
        coordinator.releaseReservation(reservation)
    }

    func preflight(_ reservation: TransactionApprovalReservation) async -> TransactionPreflightOutcome {
        await coordinator.preflight(reservation)
    }

    func retryPreparation() -> Bool {
        coordinator.retryPreparation()
    }

    func setSpeed(
        _ payload: InternalSafariRequest.TransactionSpeedPayload
    ) {
        switch payload.interaction {
        case .ended:
            guard payload.value != snapshot.gasSliderPosition else { return }
            coordinator.setFeeForSpeed(value: payload.value)
            coordinator.endSliderInteraction()
        case .cancelled:
            coordinator.endSliderInteraction(cancelled: true)
        }
    }

    func applyEdits(
        _ payload: InternalSafariRequest.TransactionEditsPayload,
        chain: EthereumNetwork
    ) -> Bool {
        let transactionSnapshot = snapshot
        let transaction = transactionSnapshot.transaction
        let fields: TransactionDraft.EditableFields
        let selectedSuggestedFee: PreparedTransactionFee?
        let nonceInput: TransactionDraft.NonceInput

        switch payload {
        case .resetNonce:
            guard transactionSnapshot.canResetNonce else { return false }
            selectedSuggestedFee = nil
            nonceInput = .automatic
            fields = transaction.editableFields
        case .suggested:
            guard let suggestedFee = transactionSnapshot.latestWalletSuggestedFee else { return false }
            selectedSuggestedFee = suggestedFee
            nonceInput = .fieldValue
            let nonce = transaction.editableFields.nonce
            switch suggestedFee {
            case .legacy(let gasPrice):
                fields = TransactionDraft.EditableFields(
                    nonce: nonce,
                    gasPriceGwei: TransactionDraft.editableGwei(fromWei: gasPrice) ?? "",
                    maxPriorityFeePerGasGwei: "",
                    maxFeePerGasGwei: ""
                )
            case .eip1559(let priority, let maximum):
                fields = TransactionDraft.EditableFields(
                    nonce: nonce,
                    gasPriceGwei: "",
                    maxPriorityFeePerGasGwei: TransactionDraft.editableGwei(fromWei: priority) ?? "",
                    maxFeePerGasGwei: TransactionDraft.editableGwei(fromWei: maximum) ?? ""
                )
            }
        case .custom(let custom):
            selectedSuggestedFee = nil
            nonceInput = custom.nonce != nil ? .manual : .fieldValue
            fields = TransactionDraft.EditableFields(
                nonce: custom.nonce ?? transaction.editableFields.nonce,
                gasPriceGwei: custom.gasPriceGwei ?? "",
                maxPriorityFeePerGasGwei: custom.maxPriorityFeePerGasGwei ?? "",
                maxFeePerGasGwei: custom.maxFeePerGasGwei ?? ""
            )
        }
        guard let edits = transaction.edits(
            from: fields,
            on: chain,
            resettingFeeTo: selectedSuggestedFee,
            nonceInput: nonceInput
        ) else { return false }
        guard edits != TransactionDraft.Edits() else { return true }
        return commit(edits)
    }

    private func commit(_ edits: TransactionDraft.Edits) -> Bool {
        guard snapshot.canEdit else { return false }
        guard coordinator.apply(edits: edits) else { return true }
        coordinator.startPreparation(forceGasCheck: true)
        return true
    }

}

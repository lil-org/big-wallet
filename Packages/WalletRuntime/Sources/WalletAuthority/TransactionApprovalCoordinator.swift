import WalletDomain
// ∅ 2026 lil org

import Foundation

public struct TransactionPreparationState: Equatable {

    public enum Phase: String, Equatable, Encodable {
        case idle
        case preparing
        case ready
        case failed
        case editing
        case reserved
        case preflighting
        case finished
    }

    private(set) var phase: Phase = .idle
    private(set) var attemptID = 0
    private(set) var transactionID: UUID?

    var allowsMutation: Bool {
        switch phase {
        case .reserved, .preflighting, .finished:
            return false
        case .idle, .preparing, .ready, .failed, .editing:
            return true
        }
    }

    mutating func beginPreparation(for transactionID: UUID) -> Int {
        attemptID &+= 1
        self.transactionID = transactionID
        phase = .preparing
        return attemptID
    }

    mutating func beginEditing(_ transactionID: UUID) {
        attemptID &+= 1
        self.transactionID = transactionID
        phase = .editing
    }

    @discardableResult
    mutating func reserveForPreflight(for transactionID: UUID) -> Int? {
        guard phase == .ready,
              transactionID == self.transactionID else {
            return nil
        }
        attemptID &+= 1
        phase = .reserved
        return attemptID
    }

    @discardableResult
    mutating func beginPreflight(for transactionID: UUID) -> Int? {
        guard phase == .reserved,
              transactionID == self.transactionID else {
            return nil
        }
        phase = .preflighting
        return attemptID
    }

    func isCurrent(attemptID: Int, transactionID: UUID) -> Bool {
        attemptID == self.attemptID &&
            transactionID == self.transactionID
    }

    @discardableResult
    mutating func markReady(
        attemptID: Int,
        transactionID: UUID
    ) -> Bool {
        guard phase == .preparing,
              isCurrent(
                attemptID: attemptID,
                transactionID: transactionID
              ) else {
            return false
        }
        phase = .ready
        return true
    }

    @discardableResult
    mutating func markFailed(
        attemptID: Int,
        transactionID: UUID
    ) -> Bool {
        guard (phase == .preparing || phase == .preflighting),
              isCurrent(
                attemptID: attemptID,
                transactionID: transactionID
              ) else {
            return false
        }
        phase = .failed
        return true
    }

    @discardableResult
    mutating func rejectPreparation(attemptID: Int, transactionID: UUID) -> Bool {
        guard (phase == .preparing || phase == .ready),
              isCurrent(attemptID: attemptID, transactionID: transactionID) else { return false }
        self.attemptID &+= 1
        phase = .failed
        return true
    }

    @discardableResult
    mutating func restoreReady(
        attemptID: Int,
        transactionID: UUID
    ) -> Bool {
        guard phase == .reserved,
              isCurrent(
                  attemptID: attemptID,
                  transactionID: transactionID
              ) else {
            return false
        }
        self.attemptID &+= 1
        phase = .ready
        return true
    }

    @discardableResult
    mutating func beginUnsafeFeeEditing(
        attemptID: Int,
        transactionID: UUID
    ) -> Bool {
        guard phase == .preflighting,
              isCurrent(
                  attemptID: attemptID,
                  transactionID: transactionID
              ) else {
            return false
        }
        beginEditing(transactionID)
        return true
    }

    @discardableResult
    mutating func returnToReview(attemptID: Int, transactionID: UUID) -> Bool {
        guard phase == .preflighting,
              isCurrent(attemptID: attemptID, transactionID: transactionID) else { return false }
        self.attemptID &+= 1
        phase = .ready
        return true
    }

    func canApprove(
        transactionID: UUID,
        transactionIsReady: Bool
    ) -> Bool {
        phase == .ready &&
            transactionID == self.transactionID &&
            transactionIsReady
    }

    mutating func finish() {
        attemptID &+= 1
        transactionID = nil
        phase = .finished
    }

}

public struct TransactionApprovalReservation: Equatable, Sendable {
    public let review: ReviewedTransaction
    fileprivate let coordinatorID: UUID
    let attemptID: Int
    var transactionID: UUID { review.draft.id }
}

public enum TransactionPreflightOutcome: Sendable {
    case approved(PreflightedTransaction)
    case reviewRequired
    case invalidated
}

public enum TransactionReviewNotice: Equatable, Sendable {
    case preparationFailed(TransactionPreparationFailure)
    case feesUpdated
    case nonceChanged(BigUInt, feesUpdated: Bool = false)
    case unsafeFees
    case feesUnavailable

    var allowsRetry: Bool {
        switch self {
        case .preparationFailed(.unsafeFees), .unsafeFees, .feesUpdated, .nonceChanged: false
        case .preparationFailed, .feesUnavailable: true
        }
    }
}

public struct TransactionApprovalSnapshot {
    public let transaction: TransactionDraft
    public let phase: TransactionPreparationState.Phase
    public let attemptID: Int
    public let suggestedNonce: String?
    public let canResetNonce: Bool
    public let latestWalletSuggestedFee: PreparedTransactionFee?
    public let hasVerifiedFeeEstimate: Bool
    public let hasGasSpeedInfo: Bool
    public let gasSliderPosition: Double
    public let speedPriorityFeePerGas: BigUInt?
    public let allowsMutation: Bool
    public let canApprove: Bool
    public let canEdit: Bool
    public let notice: TransactionReviewNotice?
    public let canRetryPreparation: Bool
}

@MainActor
public final class TransactionApprovalCoordinator {
    private struct RequestToken: Equatable, Hashable, Sendable {
        enum Kind: Equatable, Hashable, Sendable {
            case preparation
            case preflight
        }

        let attemptID: Int
        let transactionID: UUID
        let kind: Kind
    }

    private struct State {
        var transaction: TransactionDraft
        let action: SendTransactionAction
        var network: EthereumNetwork { action.chain }
        var preparation = TransactionPreparationState()
        var hasPendingSliderPreparation = false
        var suggestedNonce: String?
        var verifiedFeeEstimate: GasEstimate?
        var gasSpeedConfiguration = GasSpeedConfiguration()
        var requiresGasCheck = false
        var requiresFeeObservation = false
        var isSliderInteractionActive = false
        var notice: TransactionReviewNotice?
    }

    private struct PreflightResolution: Sendable {
        let attemptID: Int
        let outcome: TransactionPreflightOutcome
    }

    private final class PreparationRequest {
        let token: RequestToken
        var task: Task<Void, Never>?

        init(token: RequestToken) {
            self.token = token
        }
    }

    private final class PreflightRequest {
        let review: ReviewedTransaction
        let token: RequestToken
        var task: Task<Void, Never>?
        private var continuation: CheckedContinuation<PreflightResolution, Never>?

        init(
            token: RequestToken,
            review: ReviewedTransaction,
            continuation: CheckedContinuation<PreflightResolution, Never>
        ) {
            self.review = review
            self.token = token
            self.continuation = continuation
        }

        func resolve(_ resolution: PreflightResolution) {
            let continuation = continuation
            self.continuation = nil
            continuation?.resume(returning: resolution)
        }
    }

    private enum ActiveRequest {
        case preparation(PreparationRequest)
        case preflight(PreflightRequest)

        var token: RequestToken {
            switch self {
            case .preparation(let request): request.token
            case .preflight(let request): request.token
            }
        }

        func cancel(attemptID: Int) {
            switch self {
            case .preparation(let request):
                request.task?.cancel()
            case .preflight(let request):
                request.task?.cancel()
                request.resolve(.init(attemptID: attemptID, outcome: .invalidated))
            }
        }
    }

    private let coordinatorID = UUID()
    private var state: State
    private let operations: TransactionApprovalOperations
    private let monotonicClock: @Sendable () -> ContinuousClock.Instant
    private var activeRequest: ActiveRequest?
    public var onSnapshot: (TransactionApprovalSnapshot) -> Void

    public convenience init(
        action: SendTransactionAction,
        operations: TransactionApprovalOperations,
        onSnapshot: @escaping (TransactionApprovalSnapshot) -> Void = { _ in }
    ) {
        self.init(action: action, operations: operations, monotonicClock: { .now }, onSnapshot: onSnapshot)
    }

    init(
        action: SendTransactionAction,
        operations: TransactionApprovalOperations,
        monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant,
        onSnapshot: @escaping (TransactionApprovalSnapshot) -> Void = { _ in }
    ) {
        let transaction = action.transaction
        state = State(transaction: transaction, action: action)
        if transaction.nonceIsAutomatic {
            state.suggestedNonce = transaction.decimalNonceString
        }
        self.operations = operations
        self.monotonicClock = monotonicClock
        self.onSnapshot = onSnapshot
    }

    public var snapshot: TransactionApprovalSnapshot {
        let transaction = state.transaction
        let canEdit: Bool
        if state.preparation.allowsMutation &&
            state.preparation.phase != .preparing {
            if case .automatic = transaction.feeIntent {
                canEdit = transaction.preparedFee != nil
                    || state.preparation.phase == .failed
            } else {
                canEdit = true
            }
        } else {
            canEdit = false
        }
        return TransactionApprovalSnapshot(
            transaction: transaction,
            phase: state.preparation.phase,
            attemptID: state.preparation.attemptID,
            suggestedNonce: state.suggestedNonce,
            canResetNonce: transaction.nonce != nil && !transaction.nonceIsAutomatic,
            latestWalletSuggestedFee: state.verifiedFeeEstimate?.suggestedFee(
                for: transaction.feeIntent
            ),
            hasVerifiedFeeEstimate: state.verifiedFeeEstimate != nil,
            hasGasSpeedInfo: state.gasSpeedConfiguration.info != nil,
            gasSliderPosition: state.gasSpeedConfiguration.sliderPosition(for: transaction),
            speedPriorityFeePerGas: state.gasSpeedConfiguration.speedPriorityFeePerGas(for: transaction),
            allowsMutation: state.preparation.allowsMutation,
            canApprove: state.preparation.canApprove(
                transactionID: transaction.id,
                transactionIsReady: transaction.isReadyForApproval(
                    on: state.network
                )
            ),
            canEdit: canEdit,
            notice: state.notice,
            canRetryPreparation: state.preparation.phase == .failed && state.notice?.allowsRetry == true
        )
    }

    private func isCurrent(
        _ token: RequestToken
    ) -> Bool {
        guard state.preparation.isCurrent(
            attemptID: token.attemptID,
            transactionID: token.transactionID
        ) else {
            return false
        }
        switch token.kind {
        case .preparation:
            return state.preparation.phase == .preparing
        case .preflight:
            return state.preparation.phase == .preflighting
        }
    }

    private func acceptsPreparationUpdate(
        _ token: RequestToken
    ) -> Bool {
        guard token.kind == .preparation,
              state.preparation.isCurrent(
                attemptID: token.attemptID,
                transactionID: token.transactionID
              ) else {
            return false
        }
        return state.preparation.phase == .preparing ||
            state.preparation.phase == .ready
    }

    private func isCurrent(_ reservation: TransactionApprovalReservation) -> Bool {
        reservation.coordinatorID == coordinatorID && state.preparation.phase == .reserved && state.preparation.isCurrent(
            attemptID: reservation.attemptID, transactionID: reservation.transactionID
        )
    }

    public func startPreparation(forceGasCheck: Bool) {
        guard state.preparation.allowsMutation else { return }
        state.notice = nil
        state.hasPendingSliderPreparation = false
        state.isSliderInteractionActive = false
        state.verifiedFeeEstimate = nil
        state.requiresGasCheck = state.requiresGasCheck || forceGasCheck || state.transaction.requiresGasReestimation
        let transaction = state.transaction
        let attemptID = state.preparation.beginPreparation(for: transaction.id)
        let token = RequestToken(attemptID: attemptID, transactionID: transaction.id, kind: .preparation)
        cancelActiveRequest()
        publishSnapshot()
        guard isCurrent(token) else { return }
        runPreparation(token: token, transaction: transaction, forceGasCheck: state.requiresGasCheck)
    }

    var reviewForApproval: ReviewedTransaction? {
        let action = state.action
        guard snapshot.canApprove else { return nil }
        return ReviewedTransaction(state.transaction, reviewedNetwork: action.resolvedNetwork,
            approvedAccount: .init(walletID: action.walletId, account: action.account))
    }

    public func reserveForPreflight() -> TransactionApprovalReservation? {
        guard let review = reviewForApproval,
            let attemptID = state.preparation.reserveForPreflight(for: state.transaction.id)
        else { return nil }
        let reservation = TransactionApprovalReservation(review: review, coordinatorID: coordinatorID, attemptID: attemptID)
        cancelActiveRequest()
        publishSnapshot()
        return isCurrent(reservation) ? reservation : nil
    }

    @discardableResult
    public func releaseReservation(_ reservation: TransactionApprovalReservation) -> Bool {
        guard isCurrent(reservation),
            state.preparation.restoreReady(
                attemptID: reservation.attemptID, transactionID: reservation.transactionID
            )
        else { return false }
        publishSnapshot()
        return true
    }

    public func preflight(_ reservation: TransactionApprovalReservation) async -> TransactionPreflightOutcome {
        guard isCurrent(reservation) else { return .invalidated }
        guard !Task.isCancelled else {
            cancelPreflight(reservation)
            return .invalidated
        }
        let resolution: PreflightResolution = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    cancelPreflight(reservation)
                    continuation.resume(returning: .init(attemptID: snapshot.attemptID, outcome: .invalidated))
                    return
                }
                guard isCurrent(reservation),
                    let attemptID = state.preparation.beginPreflight(for: state.transaction.id)
                else {
                    continuation.resume(returning: .init(attemptID: snapshot.attemptID, outcome: .invalidated))
                    return
                }
                state.notice = nil
                let token = RequestToken(attemptID: attemptID, transactionID: reservation.transactionID, kind: .preflight)
                cancelActiveRequest()
                let request = PreflightRequest(token: token, review: reservation.review, continuation: continuation)
                activeRequest = .preflight(request)
                publishSnapshot()
                guard !Task.isCancelled else {
                    cancelPreflight(reservation)
                    request.resolve(.init(attemptID: snapshot.attemptID, outcome: .invalidated))
                    return
                }
                guard isActive(request), isCurrent(token) else {
                    request.resolve(.init(attemptID: snapshot.attemptID, outcome: .invalidated))
                    return
                }
                runPreflight(request)
            }
        } onCancel: {
            Task { @MainActor in self.cancelPreflight(reservation) }
        }
        guard !Task.isCancelled, resolution.attemptID == snapshot.attemptID else { return .invalidated }
        return resolution.outcome
    }

    @discardableResult
    public func retryPreparation() -> Bool {
        guard snapshot.canRetryPreparation else { return false }
        startPreparation(forceGasCheck: false)
        return true
    }

    @discardableResult
    public func apply(edits: TransactionDraft.Edits) -> Bool {
        let previousTransaction = state.transaction
        guard snapshot.canEdit, state.transaction.apply(edits) else { return false }
        if state.transaction.nonce == nil { state.suggestedNonce = nil }
        state.gasSpeedConfiguration.commitAppliedEdits(edits, from: previousTransaction, to: state.transaction)
        state.notice = nil
        state.hasPendingSliderPreparation = false
        state.isSliderInteractionActive = false
        state.preparation.beginEditing(state.transaction.id)
        cancelActiveRequest()
        publishSnapshot()
        return true
    }

    public func beginSliderInteraction() {
        guard state.preparation.allowsMutation else { return }
        state.gasSpeedConfiguration.markGasSliderInteraction()
        state.isSliderInteractionActive = true
    }

    @discardableResult
    public func setFeeForSpeed(value: Double) -> Bool {
        guard state.preparation.allowsMutation,
            state.transaction.feeBasisBaseFeePerGas != nil,
            let info = state.gasSpeedConfiguration.info
        else { return false }
        state.gasSpeedConfiguration.markGasSliderInteraction()
        let previousFee = state.transaction.preparedFee
        let previousProvenance = state.transaction.feeProvenance
        let previousPosition = state.gasSpeedConfiguration.sliderPosition(for: state.transaction)
        state.transaction.setFeeForSpeed(value: value, inRelationTo: info)
        state.gasSpeedConfiguration.recordSelectedSliderPosition(value, for: state.transaction)
        guard state.transaction.preparedFee != previousFee || state.transaction.feeProvenance != previousProvenance
        else {
            if state.gasSpeedConfiguration.sliderPosition(for: state.transaction) != previousPosition {
                publishSnapshot()
            }
            return false
        }
        state.gasSpeedConfiguration.markGasSliderFeeChange()
        guard state.isSliderInteractionActive else {
            startPreparation(forceGasCheck: false)
            return true
        }
        if !state.hasPendingSliderPreparation {
            state.hasPendingSliderPreparation = true
            state.notice = nil
            state.preparation.beginEditing(state.transaction.id)
            cancelActiveRequest()
        }
        publishSnapshot()
        return true
    }

    @discardableResult
    public func endSliderInteraction(cancelled: Bool = false) -> Bool {
        state.isSliderInteractionActive = false
        let hadPendingMutation = state.hasPendingSliderPreparation
        state.hasPendingSliderPreparation = false
        let didInstallPendingQuote = state.gasSpeedConfiguration.endGasSliderInteraction(
            didChangeFee: !cancelled && hadPendingMutation
        )
        if hadPendingMutation, !cancelled, state.preparation.allowsMutation {
            startPreparation(forceGasCheck: false)
        } else if didInstallPendingQuote {
            publishSnapshot()
        }
        return hadPendingMutation
    }

    public func invalidate() {
        state.notice = nil
        state.hasPendingSliderPreparation = false
        state.isSliderInteractionActive = false
        state.preparation.finish()
        cancelActiveRequest()
        publishSnapshot()
    }

    private func cancelPreflight(_ reservation: TransactionApprovalReservation) {
        guard
            state.preparation.isCurrent(
            attemptID: reservation.attemptID, transactionID: reservation.transactionID
        ), snapshot.phase == .reserved || snapshot.phase == .preflighting else { return }
        invalidate()
    }

    private func receivePreparationUpdate(_ event: TransactionPreparationEvent, token: RequestToken) {
        guard acceptsPreparationUpdate(token) else { return }
        if case .interpretation(let interpretation) = event {
            state.transaction.interpretation = interpretation
        } else {
            guard isCurrent(token) else { return }
            switch event {
            case .nonce(let nonce):
                guard let suggested = TransactionDraft.parseNonce(nonce, allowPrefixless: true) else {
                    rejectPreparation(token)
                    return
                }
                if state.transaction.nonce != nil, !state.transaction.nonceIsAutomatic {
                    if state.transaction.nonceValue != suggested { rejectPreparation(token) }
                    return
                }
                state.transaction.setSuggestedNonce(nonce)
                state.suggestedNonce = suggested.description
            case .gasLimit(let gas):
                guard let limit = EthereumQuantity.parseUInt256(gas, allowPrefixless: true), state.transaction.permitsGasLimit(limit) else {
                    rejectPreparation(token)
                    return
                }
                state.transaction.estimatedGasLimit = gas
            case .resolvedFee(let update):
                state.transaction.applyFeeUpdate(update)
            case .interpretation, .feeEstimate, .ready:
                return
            }
        }
        publishSnapshot()
    }

    private func receivePreparationEstimate(_ estimate: GasEstimate, token: RequestToken) {
        guard token.kind == .preparation, isCurrent(token) else { return }
        guard estimate.matchesChain(of: state.network) else {
            rejectPreparation(token)
            return
        }
        if !install(estimate) {
            guard markFeesUnavailable(token) else { return }
            cancelActiveRequest()
        }
        publishSnapshot()
    }

    private func receivePreparationResult(
        _ result: Result<Void, TransactionPreparationFailure>, token: RequestToken
    ) {
        guard token.kind == .preparation, isCurrent(token) else { return }
        switch result {
        case .success:
            if state.requiresFeeObservation,
               state.verifiedFeeEstimate?.hasFeeObservation(for: state.transaction, on: state.network) != true {
                guard markFeesUnavailable(token) else { return }
                cancelActiveRequest()
                break
            }
            guard state.transaction.isReadyForApproval(on: state.network) else {
                rejectPreparation(token)
                return
            }
            guard state.preparation.markReady(attemptID: token.attemptID, transactionID: token.transactionID) else { return }
            state.requiresGasCheck = false
        case .failure(let failure):
            if failure == .gasPriceUnavailable {
                guard markFeesUnavailable(token) else { return }
            } else {
                guard state.preparation.markFailed(attemptID: token.attemptID, transactionID: token.transactionID) else { return }
                if failure == .gasEstimationFailed { discardAutomaticNonce() }
                state.notice = .preparationFailed(failure)
            }
            if state.verifiedFeeEstimate == nil {
                clearFeeEstimate()
            }
            clearActiveRequest(token)
        }
        publishSnapshot()
    }

    private func rejectPreparation(_ token: RequestToken) {
        guard state.preparation.rejectPreparation(attemptID: token.attemptID, transactionID: token.transactionID) else { return }
        state.notice = .preparationFailed(.invalidTransaction)
        state.verifiedFeeEstimate = nil
        state.transaction.currentBaseFeePerGas = nil
        state.transaction.nextBaseFeePerGas = nil
        cancelActiveRequest()
        publishSnapshot()
    }

    private func install(_ estimate: GasEstimate) -> Bool {
        guard estimate.lookupWasTimely else {
            state.requiresFeeObservation = true
            clearFeeEstimate()
            return false
        }
        state.verifiedFeeEstimate = estimate
        estimate.applyBaseFeeContext(to: &state.transaction)
        state.gasSpeedConfiguration.applyFetchedEstimate(estimate)
        return true
    }

    private func clearFeeEstimate() {
        state.verifiedFeeEstimate = nil
        state.transaction.currentBaseFeePerGas = nil
        state.transaction.nextBaseFeePerGas = nil
        state.gasSpeedConfiguration.applyFetchedEstimate(.init(info: nil, nextBaseFee: nil))
    }

    private func markFeesUnavailable(_ token: RequestToken) -> Bool {
        guard state.preparation.markFailed(attemptID: token.attemptID, transactionID: token.transactionID) else { return false }
        state.requiresFeeObservation = true
        state.notice = .feesUnavailable
        return true
    }

    private func publishSnapshot() {
        if let priorityFee = state.gasSpeedConfiguration.speedPriorityFeePerGas(for: state.transaction) {
            state.gasSpeedConfiguration.installTransactionFallback(feePerGas: priorityFee)
        }
        state.gasSpeedConfiguration.synchronizeSelectedSliderPosition(with: state.transaction)
        onSnapshot(snapshot)
    }

    private func runPreparation(
        token: RequestToken,
        transaction: TransactionDraft,
        forceGasCheck: Bool
    ) {
        guard isCurrent(token) else { return }
        let request = PreparationRequest(token: token)
        activeRequest = .preparation(request)
        let stream = operations.prepare(transaction, forceGasCheck, state.network)
        guard activeRequest?.token == token, isCurrent(token) else { return }
        request.task = Task { [weak self] in
            do {
                for try await event in stream {
                    try Task.checkCancellation()
                    guard let self else { return }
                    switch event {
                    case .nonce, .gasLimit, .resolvedFee, .interpretation:
                        receivePreparationUpdate(event, token: token)
                    case .feeEstimate(let estimate):
                        receivePreparationEstimate(estimate, token: token)
                    case .ready:
                        receivePreparationResult(.success(()), token: token)
                    }
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.receivePreparationResult(
                    .failure(error as? TransactionPreparationFailure ?? .invalidTransaction), token: token)
            }
            self?.clearActiveRequest(token)
        }
    }

    private func runPreflight(_ request: PreflightRequest) {
        let operation = operations.preflight
        let transaction = request.review.draft
        let network = request.review.resolvedNetwork.network
        request.task = Task { [weak self, weak request] in
            let result: TransactionFeePreflightResult
            do {
                try Task.checkCancellation()
                let fetched = try await operation(transaction, network)
                try Task.checkCancellation()
                result = fetched
            } catch {
                guard !Task.isCancelled else { return }
                result = .unavailable(GasEstimate(info: nil, nextBaseFee: nil))
            }
            guard let self, let request else { return }
            completePreflight(request, result: result)
        }
    }

    private func completePreflight(_ request: PreflightRequest, result: TransactionFeePreflightResult) {
        guard isActive(request) else { return }
        let token = request.token
        guard token.kind == .preflight, isCurrent(token) else {
            clearActiveRequest(token)
            return
        }
        guard acceptPreflightEstimate(from: result) else {
            guard markFeesUnavailable(token) else {
                clearActiveRequest(token)
                return
            }
            let resolution = PreflightResolution(attemptID: snapshot.attemptID, outcome: .reviewRequired)
            publishSnapshot()
            guard isActive(request) else { return }
            activeRequest = nil
            request.resolve(resolution)
            return
        }
        let outcome: TransactionPreflightOutcome
        switch result {
        case .safe(_, let observedAt):
            state.notice = nil
            state.hasPendingSliderPreparation = false
            state.preparation.finish()
            let observation = min(observedAt, monotonicClock())
            outcome = .approved(PreflightedTransaction(
                review: request.review,
                currentBaseFeePerGas: state.transaction.currentBaseFeePerGas,
                nextBaseFeePerGas: state.transaction.nextBaseFeePerGas,
                deadline: TransactionApprovalOperations.decisionDeadline(for: observation)
            ))
        case .nonceChanged(let nonce, _, let gas, let feeUpdate) where nonce <= TransactionDraft.maximumNonce:
            guard state.transaction.nonceIsAutomatic else {
                guard markFeesUnavailable(token) else { clearActiveRequest(token); return }
                outcome = .reviewRequired
                break
            }
            state.transaction.setSuggestedNonce(nonce.toHexString(withPrefix: true))
            state.suggestedNonce = nonce.description
            if let feeUpdate { state.transaction.applyFeeUpdate(feeUpdate) }
            if updateEstimatedGasAfterNonceChange(gas) {
                guard state.preparation.returnToReview(attemptID: token.attemptID, transactionID: token.transactionID)
                else { clearActiveRequest(token); return }
                state.notice = .nonceChanged(nonce, feesUpdated: feeUpdate != nil)
            } else {
                guard state.preparation.markFailed(attemptID: token.attemptID, transactionID: token.transactionID)
                else { clearActiveRequest(token); return }
                state.requiresGasCheck = true
                discardAutomaticNonce()
                state.notice = .preparationFailed(.gasEstimationFailed)
            }
            outcome = .reviewRequired
        case .nonceUnavailable, .nonceChanged:
            guard state.preparation.markFailed(attemptID: token.attemptID, transactionID: token.transactionID)
            else { clearActiveRequest(token); return }
            discardAutomaticNonce()
            state.notice = .preparationFailed(.nonceUnavailable)
            outcome = .reviewRequired
        case .walletManagedUpdated(let update, _):
            guard state.preparation.returnToReview(
                    attemptID: token.attemptID, transactionID: token.transactionID
                )
            else { clearActiveRequest(token); return }
            state.transaction.applyFeeUpdate(update)
            state.notice = .feesUpdated
            outcome = .reviewRequired
        case .userControlledUnsafe:
            guard state.preparation.beginUnsafeFeeEditing(
                    attemptID: token.attemptID, transactionID: token.transactionID
                )
            else { clearActiveRequest(token); return }
            state.notice = .unsafeFees
            outcome = .reviewRequired
        case .unavailable:
            guard markFeesUnavailable(token) else { clearActiveRequest(token); return }
            outcome = .reviewRequired
        }
        let resolution = PreflightResolution(attemptID: snapshot.attemptID, outcome: outcome)
        publishSnapshot()
        guard isActive(request) else { return }
        activeRequest = nil
        request.resolve(resolution)
    }

    private func discardAutomaticNonce() {
        guard state.transaction.nonceIsAutomatic else { return }
        state.transaction.nonce = nil
        state.suggestedNonce = nil
    }

    private func updateEstimatedGasAfterNonceChange(_ gas: String?) -> Bool {
        guard state.transaction.requiresGasReestimation else { return true }
        guard let gas, EthereumQuantity.parseUInt256(gas) != nil else { return false }
        var updated = state.transaction
        updated.estimatedGasLimit = gas
        guard updated.isReadyForApproval(on: state.network) else { return false }
        state.transaction = updated
        return true
    }

    private func acceptPreflightEstimate(from result: TransactionFeePreflightResult) -> Bool {
        let estimate: GasEstimate
        let requiresTimelyEstimate: Bool
        switch result {
        case .safe(let value, _), .nonceChanged(_, let value, _, _), .walletManagedUpdated(_, let value), .userControlledUnsafe(let value):
            estimate = value
            requiresTimelyEstimate = true
        case .nonceUnavailable(let value), .unavailable(let value):
            estimate = value
            requiresTimelyEstimate = false
        }
        guard estimate.matchesChain(of: state.network) else {
            clearFeeEstimate()
            return false
        }
        if case .safe = result, !estimate.hasFeeObservation(for: state.transaction, on: state.network) {
            clearFeeEstimate()
            return false
        }
        return install(estimate) || !requiresTimelyEstimate
    }

    private func isActive(_ request: PreflightRequest) -> Bool {
        guard case .preflight(let current) = activeRequest else { return false }
        return current === request
    }

    private func cancelActiveRequest() {
        let request = activeRequest
        activeRequest = nil
        request?.cancel(attemptID: snapshot.attemptID)
    }

    private func clearActiveRequest(_ token: RequestToken) {
        guard activeRequest?.token == token else { return }
        let request = activeRequest
        activeRequest = nil
        if case .preflight(let request) = request {
            request.resolve(.init(attemptID: snapshot.attemptID, outcome: .invalidated))
        }
    }

    isolated deinit {
        activeRequest?.cancel(attemptID: snapshot.attemptID)
    }
}

import Foundation

public struct TransactionApprovalOperations: Sendable {
    package static let maximumDecisionAge: TimeInterval = 30

    package static func decisionDeadline(for observation: ContinuousClock.Instant) -> ContinuousClock.Instant {
        observation.advanced(by: .seconds(maximumDecisionAge))
    }

    public typealias Prepare =
        @MainActor (TransactionDraft, Bool, EthereumNetwork) -> AsyncThrowingStream<TransactionPreparationEvent, Error>
    public typealias Preflight = @MainActor @Sendable (TransactionDraft, EthereumNetwork) async throws -> TransactionFeePreflightResult

    public let prepare: Prepare
    public let preflight: Preflight

    public nonisolated init(prepare: @escaping Prepare, preflight: @escaping Preflight) {
        self.prepare = prepare
        self.preflight = preflight
    }

}

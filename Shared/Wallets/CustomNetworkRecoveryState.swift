import Foundation
import WalletAuthority

@MainActor
final class CustomNetworkRecoveryState {
    enum Outcome: Equatable {
        case healthy, reset, changed, unavailable

        var title: String {
            switch self {
            case .healthy: Strings.customNetworksReady
            case .reset: Strings.customNetworksReset
            case .changed, .unavailable: Strings.customNetworkRecoveryFailed
            }
        }

        var message: String {
            switch self {
            case .healthy: Strings.customNetworksNoRepairNeeded
            case .reset: Strings.customNetworksCanBeAddedAgain
            case .changed: Strings.customNetworkRecoveryChanged
            case .unavailable: Strings.customNetworkRecoveryRetry
            }
        }
    }

    enum Event {
        case confirm(UUID)
        case finished(Outcome?)
    }

    private enum Phase {
        case inspecting
        case confirming(CheckedContinuation<Answer?, Never>)
        case resetting
    }

    private struct Answer: Sendable {
        let confirmed: Bool
        let dismiss: @MainActor @Sendable () async -> Void
    }

    private struct Attempt {
        let id = UUID()
        var phase: Phase = .inspecting
    }

    private var attempt: Attempt?
    private var task: Task<Void, Never>?

    var isActive: Bool { attempt != nil }
    var confirmationID: UUID? {
        guard case .confirming = attempt?.phase else { return nil }
        return attempt?.id
    }

    isolated deinit { cancel() }

    func start(
        access: WalletAccessController,
        prepare: @escaping @MainActor (WalletAccessSession) async throws -> CustomNetworkRecovery?,
        recover: @escaping @MainActor (CustomNetworkRecovery, WalletAccessSession) async throws -> Void,
        dismissPreferences: @escaping @MainActor () async -> Void = {},
        canPresent: @escaping @MainActor () -> Bool,
        notify: @escaping @MainActor (Event) -> Void
    ) {
        guard !isActive, let session = access.session else { return }
        let current = Attempt()
        attempt = current
        let generation = access.generation
        task = Task { [weak self] in
            var outcome: Outcome?
            defer {
                if self?.attempt?.id == current.id {
                    self?.attempt = nil
                    self?.task = nil
                    notify(.finished(outcome))
                }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && access.session === session &&
                    access.validateCurrentAccess(expectedGeneration: generation) &&
                    canPresent() && self?.attempt?.id == current.id
            }
            guard !Task.isCancelled else { return }
            await dismissPreferences()
            guard isCurrent() else { return }
            do {
                guard try access.requireCurrentAccess(expectedGeneration: generation) === session else { return }
                let recovery = try await prepare(session)
                guard isCurrent() else { return }
                guard let recovery else { outcome = .healthy; return }
                let answer: Answer? = await withCheckedContinuation { continuation in
                    guard let self, self.attempt?.id == current.id else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.attempt?.phase = .confirming(continuation)
                    notify(.confirm(current.id))
                }
                guard let answer else { return }
                await answer.dismiss()
                guard answer.confirmed, isCurrent() else { return }
                try await recover(recovery, session)
                if isCurrent() { outcome = .reset }
            } catch {
                guard !(error is CancellationError), isCurrent() else { return }
                outcome = switch error {
                case CustomNetworkRecoveryError.changed: .changed
                default: .unavailable
                }
            }
        }
    }

    func respond(_ confirmed: Bool, id: UUID, dismiss: @escaping @MainActor @Sendable () async -> Void = {}) {
        guard let attempt, attempt.id == id, case .confirming(let answer) = attempt.phase else { return }
        self.attempt?.phase = .resetting
        answer.resume(returning: Answer(confirmed: confirmed, dismiss: dismiss))
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .confirming(let answer) = attempt?.phase { answer.resume(returning: nil) }
        attempt = nil
    }
}

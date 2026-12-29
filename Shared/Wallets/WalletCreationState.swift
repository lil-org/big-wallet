import Foundation
import WalletAuthority
import WalletDomain

@MainActor
protocol WalletCreationStore: AnyObject {
    func createWallet(access: WalletAccessSession) async throws -> WalletSnapshot
    func takeInitialBackupAuthorization(wallet: WalletSnapshot) async -> WalletAuthenticationGrant?
    func canExport(_ wallet: WalletSnapshot) -> Bool
}

extension WalletsManager: WalletCreationStore {}

@MainActor
final class WalletCreationState {
    enum Phase {
        case idle, confirming, creating, authorizing, revealing, finishingWithoutReveal
    }

    enum Event {
        case saved(WalletSnapshot)
        case reveal(WalletSnapshot, WalletAuthenticationGrant?)
        case failed
        case finished
    }

    private(set) var phase = Phase.idle
    private var current: UUID?
    private var task: Task<Void, Never>?
    private var receive: ((Event) -> Void)?

    var isActive: Bool { phase != .idle }
    var isConfirmed: Bool { isActive && phase != .confirming }

    isolated deinit { task?.cancel() }

    func beginConfirmation() -> UUID? {
        guard !isActive else { return nil }
        let id = UUID()
        current = id
        phase = .confirming
        return id
    }

    func isConfirming(_ id: UUID) -> Bool {
        current == id && phase == .confirming
    }

    func cancel() {
        if let task {
            phase = .finishingWithoutReveal
            task.cancel()
            return
        }
        current = nil
        phase = .idle
        receive = nil
    }

    func backupEnded(_ id: UUID) {
        guard current == id else { return }
        switch phase {
        case .creating, .authorizing: phase = .finishingWithoutReveal
        case .revealing: finish(id)
        case .idle, .confirming, .finishingWithoutReveal: break
        }
    }

    func confirm(_ id: UUID, store: any WalletCreationStore, access: WalletAccessController,
                 receive: @escaping (Event) -> Void) {
        guard isConfirming(id) else { return }
        self.receive = receive
        phase = .creating
        let generation = access.generation
        task = Task { [weak self] in
            defer { self?.creationEnded(id) }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self?.current == id &&
                    access.validateCurrentAccess(expectedGeneration: generation) && self?.current == id
            }
            guard isCurrent() else { return }
            do {
                let session = try access.requireCurrentAccess(expectedGeneration: generation)
                let wallet = try await store.createWallet(access: session)
                guard isCurrent() else { return }
                receive(.saved(wallet))
                guard isCurrent() else { return }
                if self?.phase == .creating { self?.phase = .authorizing }
                let authorization = await store.takeInitialBackupAuthorization(wallet: wallet)
                guard isCurrent(), self?.phase == .authorizing, store.canExport(wallet) else {
                    authorization?.invalidate()
                    return
                }
                self?.phase = .revealing
                receive(.reveal(wallet, authorization))
            } catch {
                guard !(error is CancellationError), isCurrent() else { return }
                self?.finish(id, event: .failed)
            }
        }
    }

    private func creationEnded(_ id: UUID) {
        guard current == id else { return }
        task = nil
        if phase != .revealing { finish(id) }
    }

    private func finish(_ id: UUID, event: Event = .finished) {
        guard current == id else { return }
        let notify = receive
        current = nil
        phase = .idle
        task = nil
        receive = nil
        notify?(event)
    }
}

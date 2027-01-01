import Foundation
import WalletAuthority

@MainActor
final class WalletListEdits {
    enum Edit: Equatable {
        case rename
        case removal(WalletRemovalState.Scope)

        func failureMessage(for error: Error) -> String {
            switch self {
            case .rename:
                return error is WalletsMetadataService.LegacyNameMigrationRequired ? Strings.nameMigrationRequired : Strings.failedToSaveName
            case .removal(let scope):
                return scope.failureMessage(for: error)
            }
        }
    }

    private var pending = [UUID: (edit: Edit, task: Task<Void, Never>)]()
    var isEmpty: Bool { pending.isEmpty }
    var isSavingName: Bool { pending.values.contains { $0.edit == .rename } }
    var hasPendingRemoval: Bool { pending.values.contains { $0.edit != .rename } }

    isolated deinit { cancelAll() }

    func start(_ edit: Edit, access: NativeWalletAccess,
               operation: @escaping @MainActor (WalletAccessSession) async throws -> Void,
               finish: @escaping @MainActor (String?) -> Void) {
        guard access.hasCurrentPresentation, edit != .rename || !isSavingName else { return }
        let id = UUID()
        let task = Task { [weak self] in
            let failure: String?
            do {
                try Task.checkCancellation()
                let session = try access.requireCurrentAccess()
                try await operation(session)
                failure = nil
            } catch {
                failure = error is CancellationError ? nil : edit.failureMessage(for: error)
            }
            guard self?.pending.removeValue(forKey: id) != nil, access.validateCurrentAccess() else { return }
            finish(Task.isCancelled ? nil : failure)
        }
        pending[id] = (edit, task)
    }

    func cancelRemovals() {
        for item in pending.values where item.edit != .rename { item.task.cancel() }
    }

    func cancelAll() {
        let previous = pending
        pending.removeAll()
        for item in previous.values { item.task.cancel() }
    }
}

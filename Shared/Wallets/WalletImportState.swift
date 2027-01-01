import Foundation
import Observation
import WalletAuthority
import WalletDomain

@MainActor
protocol WalletImportStore: AnyObject {
    func validateWalletInput(_ input: String) async -> WalletsManager.InputValidationResult
    func prepareForImport() async -> Bool
    func addWallet(input: String, inputPassword: String?, access: WalletAccessSession) async throws -> WalletSnapshot
}

extension WalletsManager: WalletImportStore {
    func prepareForImport() async -> Bool {
        if isStoreReady { return true }
        return await reloadFromStore()
    }
}

@MainActor @Observable
final class WalletImportState {
    enum Phase: Equatable {
        case editing, prompting, preparing, importing, failed, dismissing, completed, retired

        var acceptsInput: Bool { self == .editing || self == .failed }
        var isWaiting: Bool { self == .preparing || self == .importing }
        var allowsCancellation: Bool { acceptsInput || self == .prompting || self == .preparing }
    }

    enum Event {
        case changed
        case failed(String)
        case imported(WalletSnapshot)
    }

    struct Dismissal {
        fileprivate let previous: Phase
        fileprivate let revalidate: Bool
        fileprivate let revision: UInt64
    }

    typealias PasswordReply = @MainActor (String?) -> Void

    private let store: any WalletImportStore
    private let readInput: () -> String?
    private let validateAccess: () -> Bool
    private let requireAccess: () throws -> WalletAccessSession
    private let onEvent: (Event) -> Void
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var hasInput = false
    private(set) var phase = Phase.editing
    private(set) var validation = WalletsManager.InputValidationResult.invalid

    var canSubmit: Bool { phase.acceptsInput && validation.canSubmit }
    var submitTitle: String { phase == .failed ? Strings.tryAgain : Strings.ok }
    var inputError: String? { validation == .inputTooLarge ? Strings.importInputTooLarge : nil }

    init(store: any WalletImportStore, readInput: @escaping () -> String?, validateAccess: @escaping () -> Bool,
         requireAccess: @escaping () throws -> WalletAccessSession, onEvent: @escaping (Event) -> Void) {
        self.store = store
        self.readInput = readInput
        self.validateAccess = validateAccess
        self.requireAccess = requireAccess
        self.onEvent = onEvent
    }

    isolated deinit { task?.cancel() }

    func validate(proceed: (() -> Void)? = nil) {
        guard phase.acceptsInput, validateAccess(), let input = readInput() else { return }
        cancelTask()
        let revision = revision
        hasInput = !input.isEmpty
        validation = .invalid
        phase = .editing
        task = Task { [weak self, store] in
            guard !Task.isCancelled else { return }
            let result = await store.validateWalletInput(input)
            guard let self, isCurrent(revision), readInput() == input else { return }
            task = nil
            validation = result
            onEvent(.changed)
            if canSubmit, self.revision == revision { proceed?() }
        }
        onEvent(.changed)
    }

    func submit(requestPassword: (@escaping PasswordReply) -> Void) {
        guard canSubmit, validateAccess(), let input = readInput() else { return }
        cancelTask()
        guard validation == .requiresPassword else {
            start(input: input, password: nil)
            return
        }

        let revision = revision
        phase = .prompting
        onEvent(.changed)
        guard isCurrent(revision) else { return }
        requestPassword { [weak self] password in
            guard let self, phase == .prompting, isCurrent(revision) else { return }
            guard let password else {
                phase = .editing
                onEvent(.changed)
                return
            }
            start(input: input, password: password)
        }
    }

    private func start(input: String, password: String?) {
        let revision = revision
        phase = .preparing
        task = Task { [weak self, store] in
            guard self?.isCurrent(revision) == true else { return }
            do {
                guard await store.prepareForImport() else { throw WalletsManager.LoadFailure.unavailable }
                guard let session = try self?.beginImport(revision) else { return }
                let wallet = try await store.addWallet(input: input, inputPassword: password, access: session)
                guard let self, isCurrent(revision) else { return }
                task = nil
                phase = .completed
                onEvent(.imported(wallet))
            } catch {
                guard let self, isCurrent(revision) else { return }
                task = nil
                phase = .failed
                let message: String
                if error is WalletsManager.LoadFailure { message = Strings.failedToLoad }
                else if error as? WalletImportError == .limitExceeded { message = Strings.walletImportLimitExceeded }
                else { message = Strings.failedToImportWallet }
                onEvent(.failed(message))
            }
        }
        onEvent(.changed)
    }

    private func beginImport(_ revision: UInt64) throws -> WalletAccessSession? {
        guard isCurrent(revision) else { return nil }
        let session = try requireAccess()
        guard isCurrent(revision) else { return nil }
        phase = .importing
        onEvent(.changed)
        return isCurrent(revision) ? session : nil
    }

    func beginDismissal() -> Dismissal? {
        guard phase.acceptsInput else { return nil }
        let revalidate = task != nil
        cancelTask()
        let dismissal = Dismissal(previous: phase, revalidate: revalidate, revision: revision)
        phase = .dismissing
        onEvent(.changed)
        return dismissal
    }

    func cancelDismissal(_ dismissal: Dismissal) -> Bool {
        guard phase == .dismissing, dismissal.revision == revision else { return false }
        phase = dismissal.previous
        onEvent(.changed)
        return dismissal.revalidate
    }

    func retire() {
        guard phase != .retired else { return }
        phase = .retired
        hasInput = false
        validation = .invalid
        cancelTask()
    }

    private func isCurrent(_ revision: UInt64) -> Bool {
        guard !Task.isCancelled, self.revision == revision else { return false }
        return validateAccess() && self.revision == revision
    }

    private func cancelTask() {
        revision &+= 1
        task?.cancel()
        task = nil
    }
}

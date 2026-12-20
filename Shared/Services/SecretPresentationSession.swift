import WalletDomain
import WalletAuthority
import WalletNetworking
import Foundation

func isUnreadableWalletBackup(_ error: Error) -> Bool {
    switch error {
    case WalletCredentialError.failedToRead, WalletCredentialError.invalidPasswordData, WalletsManager.Error.unreadableBackup:
        true
    default:
        false
    }
}

@MainActor
final class SecretPresentationSession {
    struct Token: Equatable, Sendable {
        fileprivate let identifier = UUID()
    }

    enum ValidationOutcome {
        case valid(WalletExportedSecret)
        case stale
        case unreadable
    }

    private var token: Token?
    private var secret: WalletExportedSecret?
    private let validateExport: @MainActor (WalletExportedSecret) async throws -> Bool
    private var validationTask: Task<Void, Never>?
    private var onValidation: (@MainActor (ValidationOutcome) -> Void)?
    private var copyRequested = false
    private var sourceRevision: UInt64 = 0

    init(validateExport: @escaping @MainActor (WalletExportedSecret) async throws -> Bool) {
        self.validateExport = validateExport
    }

    func begin() -> Token {
        invalidate()
        let token = Token()
        self.token = token
        return token
    }

    func isCurrent(_ token: Token) -> Bool {
        self.token == token
    }

    var isFinishingFailedValidation: Bool {
        validationTask != nil && secret?.isInvalidated == true
    }

    @discardableResult
    func store(_ secret: WalletExportedSecret, for token: Token) -> Bool {
        guard isCurrent(token), !copyRequested else {
            if self.secret !== secret { secret.invalidate() }
            return false
        }
        if let previous = self.secret, previous !== secret {
            cancelValidation()
            previous.invalidate()
        }
        self.secret = secret
        return true
    }

    func validateCopy(_ token: Token, changeCount: () -> Int, begin: () -> Bool,
                      then completion: @escaping @MainActor (ValidationOutcome, Int) -> Void) {
        guard isCurrent(token), !copyRequested else { return }
        copyRequested = true
        let originalCount = changeCount()
        guard isCurrent(token), begin(), isCurrent(token) else {
            completion(.stale, originalCount)
            return
        }
        startValidation(token) { completion($0, originalCount) }
    }

    func validate(_ token: Token, then completion: @escaping @MainActor (ValidationOutcome) -> Void) {
        guard !copyRequested else { return }
        startValidation(token, then: completion)
    }

    private func startValidation(_ token: Token, then completion: @escaping @MainActor (ValidationOutcome) -> Void) {
        guard isCurrent(token), let secret else { completion(.stale); return }
        onValidation = completion
        guard validationTask == nil else { return }
        validationTask = Task { [weak self, validateExport] in
            while !Task.isCancelled, let revision = self?.sourceRevision, let checkingCopy = self?.copyRequested {
                let outcome: ValidationOutcome
                do {
                    let valid = try await validateExport(secret)
                    outcome = valid && !secret.isInvalidated ? .valid(secret) : .stale
                } catch {
                    outcome = isUnreadableWalletBackup(error) ? .unreadable : .stale
                }
                guard !Task.isCancelled, let self, isCurrent(token), self.secret === secret, let finish = onValidation else { return }
                switch outcome {
                case .valid:
                    if checkingCopy != copyRequested || revision != sourceRevision { continue }
                case .unreadable where !secret.isInvalidated && revision != sourceRevision:
                    continue
                case .stale, .unreadable:
                    secret.invalidate()
                    self.secret = nil
                }
                validationTask = nil
                onValidation = nil
                finish(outcome)
                return
            }
        }
    }

    func sourceDidChange(_ completion: @escaping @MainActor (Token, ValidationOutcome) -> Void) {
        sourceRevision &+= 1
        guard validationTask == nil, let token, secret != nil else { return }
        validate(token) { completion(token, $0) }
    }

    private func cancelValidation() {
        validationTask?.cancel()
        validationTask = nil
        onValidation = nil
    }

    func invalidate() {
        token = nil
        copyRequested = false
        cancelValidation()
        secret?.invalidate()
        secret = nil
    }

    isolated deinit { invalidate() }
}

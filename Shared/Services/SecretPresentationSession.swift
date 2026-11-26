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
    private let validateExport: @MainActor (WalletExportedSecret, Bool) async throws -> Bool
    private var validationTask: Task<Void, Never>?
    private var sourceRevision: UInt64 = 0

    init(validateExport: @escaping @MainActor (WalletExportedSecret, Bool) async throws -> Bool) {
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

    @discardableResult
    func store(_ secret: WalletExportedSecret, for token: Token) -> Bool {
        guard isCurrent(token) else {
            secret.invalidate()
            return false
        }
        self.secret?.invalidate()
        self.secret = secret
        return true
    }

    func validate(_ token: Token, forCopy: Bool = false,
                  then completion: @escaping @MainActor (ValidationOutcome) -> Void) {
        guard isCurrent(token), let secret else { completion(.stale); return }
        validationTask?.cancel()
        validationTask = Task { [weak self, validateExport] in
            while !Task.isCancelled, let revision = self?.sourceRevision {
                let outcome: ValidationOutcome
                do {
                    let valid = try await validateExport(secret, forCopy)
                    outcome = valid ? .valid(secret) : .stale
                } catch {
                    outcome = isUnreadableWalletBackup(error) ? .unreadable : .stale
                }
                guard !Task.isCancelled, let self, isCurrent(token), self.secret === secret else { return }
                guard revision == sourceRevision else { continue }
                validationTask = nil
                if case .unreadable = outcome {
                    secret.invalidate()
                    self.secret = nil
                }
                completion(outcome)
                return
            }
        }
    }

    func sourceDidChange(_ completion: @escaping @MainActor (Token, ValidationOutcome) -> Void) {
        sourceRevision &+= 1
        guard validationTask == nil, let token, secret != nil else { return }
        validate(token) { completion(token, $0) }
    }

    func invalidate() {
        token = nil
        validationTask?.cancel()
        validationTask = nil
        secret?.invalidate()
        secret = nil
    }

    isolated deinit { secret?.invalidate() }
}

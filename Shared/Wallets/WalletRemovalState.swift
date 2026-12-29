import Foundation
import WalletAuthority
import WalletDomain

@MainActor
final class WalletRemovalState {
    enum Scope: Equatable {
        case account, wallet

        func failureMessage(for error: Error) -> String {
            switch error {
            case WalletsManager.Error.lastAccountChanged, WalletsManager.Error.accountSourceChanged:
                Strings.reviewChanged
            default:
                self == .wallet ? Strings.failedToRemoveWallet : Strings.somethingWentWrong
            }
        }
    }

    enum Edit {
        case removeAccount(WalletSnapshot, WalletAccount)
        case deleteWallet(WalletSnapshot, requiringSoleAccount: WalletAccount?)

        var scope: Scope {
            switch self {
            case .removeAccount: .account
            case .deleteWallet: .wallet
            }
        }

        @MainActor
        func apply(to manager: WalletsManager, access: WalletAccessSession) async throws {
            switch self {
            case .removeAccount(let wallet, let account):
                try await manager.update(wallet: wallet, removeAccounts: [account], access: access)
            case .deleteWallet(let wallet, let lastAccount):
                try await manager.delete(wallet: wallet, requiringSoleAccount: lastAccount, access: access)
            }
        }
    }

    struct Confirmation {
        fileprivate let id = UUID()
        fileprivate let wallet: WalletSnapshot
        fileprivate let lastAccount: WalletAccount?

        var title: String { lastAccount == nil ? Strings.removedWalletsCantBeRecovered : Strings.removingTheLastAccount }
        var message: String? { lastAccount == nil ? nil : Strings.removedWalletsCantBeRecovered }
        var isLastAccount: Bool { lastAccount != nil }
    }

    enum Step {
        case perform(Edit)
        case confirm(Confirmation)
    }

    private enum Phase {
        case idle
        case confirming(UUID)
        case authenticating(WalletAuthenticationChallenge, Task<Void, Never>)
    }

    private var phase = Phase.idle
    private var activeChallenge: WalletAuthenticationChallenge? {
        guard case .authenticating(let challenge, _) = phase else { return nil }
        return challenge
    }

    isolated deinit { cancel() }

    func begin(wallet: WalletSnapshot, account: WalletAccount? = nil) -> Step {
        cancel()
        if let account, wallet.isMnemonic, wallet.accounts.count > 1 {
            return .perform(.removeAccount(wallet, account))
        }
        let confirmation = Confirmation(wallet: wallet, lastAccount: wallet.isMnemonic ? account : nil)
        phase = .confirming(confirmation.id)
        return .confirm(confirmation)
    }

    func isConfirming(_ confirmation: Confirmation) -> Bool {
        guard case .confirming(confirmation.id) = phase else { return false }
        return true
    }

    func dismiss(_ confirmation: Confirmation) {
        if isConfirming(confirmation) { phase = .idle }
    }

    func confirm(
        _ confirmation: Confirmation,
        credentials: WalletCredentials,
        validate: @escaping @MainActor () -> Bool,
        authenticate: @escaping @MainActor (WalletAuthenticationChallenge) async -> WalletAuthenticationGrant?,
        perform: @escaping @MainActor (Edit) -> Void
    ) {
        guard isConfirming(confirmation) else { return }
        let challenge = credentials.makeWalletAccessChallenge()
        let task = Task { [weak self] in
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && validate() && self?.activeChallenge === challenge
            }
            defer {
                challenge.invalidate()
                if self?.activeChallenge === challenge { self?.phase = .idle }
            }
            guard isCurrent(), let grant = await authenticate(challenge) else { return }
            defer { grant.invalidate() }
            guard isCurrent(), let access = credentials.accessSession(authorization: grant) else { return }
            defer { access.invalidate() }
            guard self?.activeChallenge === challenge else { return }
            self?.phase = .idle
            perform(.deleteWallet(confirmation.wallet, requiringSoleAccount: confirmation.lastAccount))
        }
        phase = .authenticating(challenge, task)
    }

    func cancel() {
        let previous = phase
        phase = .idle
        if case .authenticating(let challenge, let task) = previous {
            challenge.invalidate()
            task.cancel()
        }
    }
}

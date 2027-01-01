import Foundation
import WalletAuthority
import WalletDomain

@MainActor
struct WalletListServices {
    let wallets: WalletsManager
    let names: AccountNames
    let rename: @MainActor (WalletSnapshot, WalletAccount?, String, WalletAccessSession) async throws -> Void
    let prepareRecovery: @MainActor (WalletAccessSession) async throws -> CustomNetworkRecovery?
    let recover: @MainActor (CustomNetworkRecovery, WalletAccessSession) async throws -> Void
}

@MainActor
final class WalletListModel: NSObject {
    enum Purpose {
        case management, selection
    }

    enum Change {
        case wallets, names, external, availability, loading
    }

    enum Content {
        case loading, failedToLoad, noData, hasData
    }

    enum Interaction {
        case enabled, publicOnly, disabled
    }

    struct Actions {
        let canEdit: Bool
        let canRename: Bool
        let canExport: Bool
        let canUseAddress: Bool
        let backupTitle: String
        let removalTitle: String
        let verificationMessage: String?

        func message(for account: WalletAccount?) -> String? {
            canUseAddress ? account?.address : verificationMessage
        }
    }

    struct Presentation {
        let store: WalletListSnapshot
        let sections: [WalletAccountSection]
        let content: Content
        let status: WalletListStatus?
        var canRetry: Bool { status?.canRetry == true }

        init(store: WalletListSnapshot, purpose: Purpose, loading: Bool, creating: Bool) {
            self.store = store
            sections = WalletAccountSection.sections(for: store.wallets)
            let failed: Bool
            if case .failed = store.loadState { failed = true } else { failed = false }
            if !sections.isEmpty { content = .hasData }
            else if store.isStoreReady { content = .noData }
            else { content = failed ? .failedToLoad : .loading }

            let unreadable = store.isStoreReady && store.wallets.contains(where: store.isWalletUnreadable)
            let needsCheck = store.isStoreReady && store.wallets.contains(where: store.needsWalletCheck)
            let retry = failed || unreadable || needsCheck
            let overLimit = store.isStoreReady && !retry && store.wallets.contains(where: store.exceedsAutomaticVerificationLimit)
            guard !store.isStoreReady || retry || overLimit || creating else {
                status = nil
                return
            }
            let message: String
            if unreadable { message = Strings.walletUnlockRecovery }
            else if store.offersRecovery && purpose == .management { message = Strings.walletRecoveryAvailable }
            else if overLimit {
                message = store.wallets.count == 1
                    ? Self.verificationMessage(for: store.wallets[0], in: store) ?? Strings.walletVerificationLimitSummary
                    : Strings.walletVerificationLimitSummary
            } else {
                message = (failed || needsCheck) && !creating && !loading ? Strings.failedToLoad : Strings.loading
            }
            status = WalletListStatus(message: message, showsRetry: retry, canRetry: retry && !loading && !creating,
                                      showsProgress: loading || creating || (!store.isStoreReady && !failed))
        }

        static func verificationMessage(for wallet: WalletSnapshot, in store: WalletListSnapshot) -> String? {
            guard store.exceedsAutomaticVerificationLimit(wallet) else { return nil }
            if store.offersRecovery { return Strings.walletRecoveryAvailable }
            guard store.isStoreReady else { return nil }
            return String(format: Strings.walletVerificationLimitFormat, WalletBackupRequest(wallet: wallet).reason.title)
        }
    }

    let wallets: WalletsManager
    private let purpose: Purpose
    private let access: NativeWalletAccess
    private let notifications: NotificationCenter
    private var loadTask: Task<Void, Never>?
    private var onChange: ((Change) -> Void)?
    private var isRetired = false

    init(wallets: WalletsManager, access: NativeWalletAccess, purpose: Purpose = .management,
         notifications: NotificationCenter = .default) {
        self.wallets = wallets
        self.purpose = purpose
        self.access = access
        self.notifications = notifications
    }

    isolated deinit {
        notifications.removeObserver(self)
        loadTask?.cancel()
    }

    func observe(_ onChange: @escaping (Change) -> Void) {
        guard !isRetired, self.onChange == nil else { return }
        self.onChange = onChange
        for name in [Notification.Name.walletsChanged, .walletDisplayNamesChanged] {
            notifications.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        notifications.addObserver(self, selector: #selector(changed(_:)), name: .walletsLoadStateChanged, object: wallets)
#if os(macOS)
        notifications.addObserver(self, selector: #selector(changed(_:)), name: .walletStoreChanged, object: wallets)
#endif
    }

    @objc private func changed(_ notification: Notification) {
        guard !isRetired else { return }
        if notification.name == .walletStoreChanged {
            onChange?(.external)
            return
        }
        guard access.validateCurrentAccess() else { return }
        switch notification.name {
        case .walletsChanged: onChange?(.wallets)
        case .walletDisplayNamesChanged: onChange?(.names)
        case .walletsLoadStateChanged: onChange?(.availability)
        default: break
        }
    }

    func presentation(creating: Bool = false) -> Presentation {
        Presentation(store: wallets.listSnapshot, purpose: purpose, loading: loadTask != nil, creating: creating)
    }

    func actions(for wallet: WalletSnapshot, account: WalletAccount? = nil, in store: WalletListSnapshot,
                 interaction: Interaction, savingName: Bool) -> Actions {
        let current = !isRetired && access.hasCurrentPresentation
        let enabled = current && interaction == .enabled
        return Actions(
            canEdit: enabled && store.canEdit(wallet),
            canRename: enabled && !savingName && store.canRename(wallet, account: account),
            canExport: enabled && store.canExport(wallet),
            canUseAddress: current && interaction != .disabled && account.map { store.canUsePublicAccount($0, wallet: wallet) } == true,
            backupTitle: WalletBackupRequest(wallet: wallet).reason.title,
            removalTitle: wallet.isMnemonic && account != nil ? Strings.removeAccount : Strings.removeWallet,
            verificationMessage: Presentation.verificationMessage(for: wallet, in: store)
        )
    }

    func startLoadingIfNeeded() {
        switch wallets.loadState {
        case .idle, .loading: load(retry: false)
        case .ready, .failed: break
        }
    }

    func retry() {
        guard !isRetired, access.hasCurrentPresentation, loadTask == nil, presentation().canRetry, access.beginAction() else { return }
        load(retry: true)
    }

    private func load(retry: Bool) {
        guard !isRetired, loadTask == nil, access.validateCurrentAccess() else { return }
        loadTask = Task { [weak self, access, wallets] in
            guard !Task.isCancelled, access.hasCurrentPresentation else { return }
            if retry { await wallets.retryWalletLoad() }
            else { await wallets.start() }
            guard let self, !Task.isCancelled, access.validateCurrentAccess() else { return }
            loadTask = nil
            onChange?(.loading)
        }
        onChange?(.loading)
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    func retire() {
        isRetired = true
        onChange = nil
        notifications.removeObserver(self)
        cancelLoad()
    }
}

import SwiftUI
import WalletDomain
import WalletAuthority

class EditAccountsViewController: WalletAccessViewController {
    private let services: WalletListServices
    private var walletsManager: WalletsManager { services.wallets }
    private let initialWallet: WalletSnapshot
    private(set) var previewState: AccountPreviewState?
    var makePreviewSession: @Sendable (WalletsManager, WalletSnapshot, WalletAccessSession) async throws -> any AccountPreviewSession = {
        try await $0.previewSession(wallet: $1, access: $2)
    }
    var waitForPreviewLayout: @MainActor () async -> Void = { await Task.yield() }
    private let preloadThreshold = 4
    private var didAppear = false
    private var closeOnAppearance = false
    private var isRetired = false

#if os(macOS)
    private let makeAccounts: AccountsListViewController.Factory
    let tableView = RightClickTableView()
    private lazy var scroll = tableView.makeScrollView(rowHeight: 32, size: NSSize(width: 210, height: 150))
    var getBackToRect: CGRect?

    init(wallet: WalletSnapshot, services: WalletListServices, access: NativeWalletAccess,
         makeAccounts: @escaping AccountsListViewController.Factory) {
        self.services = services
        self.makeAccounts = makeAccounts
        initialWallet = wallet
        super.init(access: access)
    }

    override func loadView() {
        let preview = makePreview()
        hostWalletScreen {
            AccountEditorScreen(preview: preview, scroll: scroll,
                                cancel: { [weak self] in self?.cancelEditing() },
                                retry: { [weak self] in self?.retryPreview() },
                                save: { [weak self] in self?.save() })
        }
        (scroll.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isRetired, viewIfLoaded?.window?.contentViewController === self else { return false }
            return beginWalletAction()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        appeared()
    }
#else
    let tableView = WalletActivityTableView()
    private var viewportHeight: CGFloat = 0

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let height = tableView.bounds.height
        if didAppear, height > viewportHeight { requestPaging() }
        viewportHeight = height
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        previewState?.cancelSave()
        if isBeingDismissed || navigationController?.isBeingDismissed == true { retire() }
    }

    override func walletAccessDidLock() {
        retire()
        super.walletAccessDidLock()
    }

    init(wallet: WalletSnapshot, services: WalletListServices, access: NativeWalletAccess) {
        self.services = services
        initialWallet = wallet
        super.init(access: access)
    }
#endif

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        previewState?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    private func makePreview() -> AccountPreviewState {
        let preview = AccountPreviewState(
            wallet: initialWallet,
            makeSession: { @MainActor [weak self, walletsManager, makePreviewSession] wallet in
                guard let session = try self?.requireCurrentAccess() else { throw CancellationError() }
                return try await makePreviewSession(walletsManager, wallet, session)
            },
            waitForLayout: waitForPreviewLayout,
            didChange: { [weak self] in self?.previewChanged($0) }
        )
        previewState = preview
        return preview
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard !isRetired, validateCurrentAccess() else { retire(); return }
        tableView.delegate = self
        tableView.dataSource = self
#if !os(macOS)
        let preview = makePreview()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: Strings.cancel, style: .plain, target: self, action: #selector(cancelEditing))
        tableView.accessibilityInteraction = { [weak self] in
            guard let self, !isRetired else { return false }
            return beginWalletAction()
        }
        tableView.installWalletTitle(Strings.editAccounts)
        hostWalletScreen {
            AccountEditorScreen(preview: preview, table: tableView,
                                retry: { [weak self] in self?.retryPreview() },
                                save: { [weak self] in self?.save() })
        }
#endif
        reconcileStore()
        guard !isRetired else { return }
        for name: Notification.Name in [.walletsChanged, .walletDisplayNamesChanged, .walletsLoadStateChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(reconcileStore), name: name,
                                                   object: name == .walletsLoadStateChanged ? walletsManager : nil)
        }
    }

    private func appeared() {
        guard !isRetired, validateCurrentAccess() else { return }
        didAppear = true
        if closeOnAppearance {
            closeOnAppearance = false
            closeEditor()
        } else {
            requestPaging()
        }
    }

    func retire() {
        guard !isRetired else { return }
        isRetired = true
        closeOnAppearance = false
        NotificationCenter.default.removeObserver(self)
        previewState?.invalidate()
        previewState = nil
        if isViewLoaded { tableView.reloadData() }
#if os(macOS)
        getBackToRect = nil
#endif
    }

    @objc func cancelEditing() {
        guard !isRetired, previewState?.isSaving == false, beginWalletAction() else { return }
        closeEditor()
    }

    func save() {
        guard !isRetired, beginWalletAction(), let previewState else { return }
        previewState.save { [weak self, walletsManager] wallet, accounts in
            guard let session = try self?.requireCurrentAccess() else { throw CancellationError() }
            try await walletsManager.update(wallet: wallet, enabledAccounts: accounts, access: session)
        }
    }

    func retryPreview() {
        guard !isRetired, beginWalletAction() else { return }
        previewState?.retry { [walletsManager] in _ = await walletsManager.reloadFromStore() }
    }

    private func closeEditor() {
        guard !isRetired, validateCurrentAccess() else { return }
#if os(macOS)
        guard let window = viewIfLoaded?.window?.windowController as? WalletWindowController,
              window.contentViewController === self else { closeOnAppearance = true; return }
        let accounts = makeAccounts(walletAccess)
        accounts.getBackToRect = getBackToRect
        window.installProtectedContent(accounts, access: walletAccess)
#else
        guard didAppear else { closeOnAppearance = true; return }
        retire()
        let presenter = navigationController?.presentingViewController ?? presentingViewController
        (presenter ?? self).dismiss(animated: true)
#endif
    }

    @objc private func reconcileStore() {
        guard !isRetired, validateCurrentAccess(), let previewState else { return }
        previewState.reconcileStore(loadState: walletsManager.loadState, isReady: walletsManager.isStoreReady,
                                    wallet: walletsManager.currentWallet(id: previewState.wallet.id))
    }

    private func previewChanged(_ change: AccountPreviewState.Change) {
        guard !isRetired, validateCurrentAccess(), let previewState else { retire(); return }
#if os(macOS)
        tableView.isEnabled = !previewState.isSaving
#else
        let presentation: UIViewController = navigationController ?? self
        presentation.isModalInPresentation = previewState.isSaving
        navigationItem.leftBarButtonItem?.isEnabled = !previewState.isSaving
        tableView.isUserInteractionEnabled = !previewState.isSaving
#endif
        switch change {
        case .reload, .initialPage:
            tableView.reloadData()
            if change == .initialPage { requestPaging() }
        case let .append(range):
#if os(macOS)
            tableView.insertRows(at: IndexSet(integersIn: range))
#else
            tableView.insertRows(at: range.map { IndexPath(row: $0, section: 0) }, with: .none)
#endif
            requestPaging()
        case .selection, .status:
            break
        case .close:
            NotificationCenter.default.removeObserver(self)
            closeEditor()
        case .saveFailed:
#if os(macOS)
            presentMessageAlert(Strings.somethingWentWrong, style: .informational)
#else
            showMessageAlert(text: Strings.somethingWentWrong)
#endif
        }
    }

    private func row(at index: Int) -> AccountPreviewRow? {
        guard let previewState, previewState.accounts.indices.contains(index) else { return nil }
        let account = previewState.accounts[index]
        return AccountPreviewRow(preview: previewState, account: account, title: services.names.label(for: account, walletID: previewState.wallet.id)) { [weak self] in
            self?.toggle(index, expected: account)
        }
    }

    private func toggle(_ index: Int, expected: WalletAccount? = nil) {
        guard !isRetired, beginWalletAction(), let previewState, previewState.canEdit,
              previewState.accounts.indices.contains(index),
              expected == nil || expected == previewState.accounts[index] else { return }
        previewState.toggle(at: index)
    }

    private func requestPaging(after row: Int? = nil) {
        guard !isRetired, hasCurrentWalletPresentation, let previewState else { return }
        if let row, row < previewState.accounts.count - preloadThreshold { return }
        previewState.requestPaging { [weak self] in
            guard let self, didAppear, !isRetired, validateCurrentAccess(),
                  let count = self.previewState?.accounts.count, count > 0 else { return false }
            if count < preloadThreshold { return true }
            let threshold = count - preloadThreshold
#if os(macOS)
            tableView.layoutSubtreeIfNeeded()
            guard !isRetired else { return false }
            let visible = tableView.rows(in: tableView.visibleRect)
            return visible.length > 0 && NSMaxRange(visible) > threshold ||
                tableView.frame.height <= scroll.contentView.bounds.height
#else
            view.layoutIfNeeded()
            tableView.layoutIfNeeded()
            guard !isRetired else { return false }
            if tableView.indexPathsForVisibleRows?.contains(where: { $0.row >= threshold }) == true { return true }
            let insets = tableView.adjustedContentInset
            return tableView.contentSize.height <= max(0, tableView.bounds.height - insets.top - insets.bottom)
#endif
        }
    }
}

#if os(macOS)
extension EditAccountsViewController: NativeWalletProtectedContent, WalletDialog, NSTableViewDelegate, NSTableViewDataSource {
    func submit() { save() }
    func cancel() { cancelEditing() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }

    func numberOfRows(in tableView: NSTableView) -> Int { previewState?.accounts.count ?? 0 }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard let content = self.row(at: row) else { return nil }
        return tableView.walletRow(content, interactive: true)
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        requestPaging(after: row)
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        toggle(row)
        return false
    }
}
#else
extension EditAccountsViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { previewState?.accounts.count ?? 0 }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        self.tableView.accountCell(at: indexPath, separatorInset: 76) { _ in row(at: indexPath.row) }
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        requestPaging(after: indexPath.row)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        toggle(indexPath.row)
    }
}
#endif

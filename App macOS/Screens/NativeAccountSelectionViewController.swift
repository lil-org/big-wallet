import WalletDomain
import WalletAuthority
import WalletNetworking
import SwiftUI

final class NativeAccountSelectionViewController: WalletAccessViewController, NativeWalletProtectedContent, WalletDialog {
    private var isRetired = false
    let accountSelection: NativeAccountSelectionSession
    let walletsManager: WalletsManager
    var openWalletManagement: @MainActor () async -> Bool
    private var loadTask: Task<Void, Never>?
    private(set) var managementTask: Task<Void, Never>?
    private var isOpeningWalletManagement = false
    private var cellModels = [CellModel]()

    private enum CellModel {
        case wallet(WalletAccountListRow)
        case manageWallets
        case approvalGuidance
    }

    let list = AccountListPresentation()
    let presentation: AccountSelectionPresentation
    var tableView: RightClickTableView { list.tableView }
    private var wallets: [WalletSnapshot] { walletsManager.walletsForDisplay }
    private var hasActivePresentation: Bool { !isRetired && accountSelection.review.isActive && !accountSelection.hasCompleted }
    private var hasCurrentPresentation: Bool { hasActivePresentation && walletAccess.hasCurrentPresentation }
    private var hasReadySelection: Bool { hasCurrentPresentation && walletsManager.isStoreReady }
    private var canSelectEthereumNetwork: Bool { accountSelection.canSelectEthereumNetwork }

    init(
        accountSelection: NativeAccountSelectionSession,
        access: NativeWalletAccess,
        walletsManager: WalletsManager = ApplicationServices.shared.wallets,
        openWalletManagement: @escaping @MainActor () async -> Bool = DockAppLauncher.openDockApp
    ) {
        self.accountSelection = accountSelection
        presentation = AccountSelectionPresentation(mode: accountSelection.mode)
        self.walletsManager = walletsManager
        self.openWalletManagement = openWalletManagement
        super.init(access: access)
    }

    required init?(coder: NSCoder) { return nil }

    private func validateUserActions() -> Bool { walletAccess.validateCurrentAccess() && hasCurrentPresentation }

    private func validateSelectionActions() -> Bool { validateUserActions() && walletsManager.isStoreReady }

    func retire() {
        isRetired = true
        invalidateNativeApprovalReview()
        cellModels.removeAll()
        presentation.origin.setApprovalOrigin(nil)
        list.status = nil
        NotificationCenter.default.removeObserver(self)
        if isViewLoaded {
            tableView.reloadData()
            Window.clearText(in: view)
        }
    }

    isolated deinit {
        loadTask?.cancel()
        managementTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override func loadView() {
        hostWalletScreen(size: WalletWindowSize.selection) {
            AccountsListView(list: list, retry: { [weak self] in self?.retryWalletLoad() }) {
                AccountSelectionHeader(presentation: presentation)
            } footer: {
                AccountSelectionActions(presentation: presentation,
                                        secondary: { [weak self] in self?.cancelOrDisconnect() },
                                        selectNetwork: { [weak self] in self?.selectNetwork() },
                                        submit: { [weak self] in self?.submit() })
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        accountSelection.review.register(self)
        guard validateUserActions() else { return }
        (tableView.enclosingScrollView?.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, hasActivePresentation, viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(rowClicked(_:))
        tableView.keyboardActivation = { [weak self] in
            guard let self else { return }
            activateRow(at: tableView.selectedRow)
        }
#if BW_SAFARI_VM_TESTING
        tableView.setAccessibilityIdentifier("safari.approval.accounts")
#endif
        if walletsManager.isStoreReady { validateSelectedAccounts() }
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged), name: .walletDisplayNamesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletLoadStateChanged), name: .walletsLoadStateChanged, object: walletsManager)
        updateLoadPresentation()
        startLoadingIfNeeded()
        if let account = accountSelection.selectedAccounts.first { scrollTo(specificWalletAccount: account) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard hasCurrentPresentation else { return }
        reloadHeader()
        updateLoadStatus()
        startLoadingIfNeeded()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        loadTask?.cancel()
        loadTask = nil
    }

    private func reloadHeader() {
        guard !isRetired else { return }
        presentation.origin.setApprovalOrigin(nativeApprovalPeer?.name)
    }

    private func updateBottomButtons() {
        guard hasCurrentPresentation else { return }
        presentation.connected = walletsManager.isStoreReady && !accountSelection.initiallyConnectedProviders.isEmpty
        presentation.needsNetwork = accountSelection.needsNetworkSelection
        presentation.primaryTitle = presentation.needsNetwork ? Strings.selectNetwork : (presentation.connected ? Strings.ok : Strings.connect)
        presentation.secondaryTitle = presentation.connected ? Strings.disconnect : Strings.cancel
        presentation.canSubmit = hasReadySelection && !accountSelection.selectedAccounts.isEmpty
        presentation.showsNetwork = !presentation.needsNetwork && canSelectEthereumNetwork
        presentation.canSelectNetwork = hasReadySelection
        presentation.canCancel = true
        if let network = accountSelection.network {
            presentation.networkName = ApprovalTextSanitizer.networkLabel(network)
            presentation.mainnet = network.isEthMainnet
        } else {
            presentation.networkName = Strings.selectNetwork
            presentation.mainnet = true
        }
    }

    private func disableAccountSelectionControls() {
        guard isViewLoaded else { return }
        list.status?.canRetry = false
        presentation.canSelectNetwork = false
        presentation.canSubmit = false
        presentation.canCancel = false
        tableView.isEnabled = false
        tableView.keyboardActivation = nil
        tableView.enumerateAvailableRowViews { row, _ in
            (row as? AccountCellView)?.selectionButton?.isEnabled = false
            (row as? HostedTableRow<AccountOptionRow>)?.host.rootView = AccountOptionRow(
                title: Strings.manageWallets, isEnabled: false, compact: true
            )
        }
    }

    private func cancelMenuTracking() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView as? AccountsHeaderRowView)?.cancelMenuTracking()
        }
    }

    private func updateCellModels() {
        guard !isRetired else { return }
        cellModels = WalletAccountListRow.makeRows(wallets: wallets).map(CellModel.wallet)
        guard walletsManager.isStoreReady else { return }
        if !wallets.contains(where: { $0.accounts.contains(where: accountCanBeSelected) }) {
            cellModels.append(.approvalGuidance)
        }
        cellModels.append(.manageWallets)
    }

    private func walletForRow(_ row: Int) -> WalletSnapshot? {
        guard cellModels.indices.contains(row), case .wallet(let item) = cellModels[row] else { return nil }
        return item.wallet
    }

    private func accountForRow(_ row: Int) -> WalletAccount? {
        guard cellModels.indices.contains(row), case .wallet(let item) = cellModels[row] else { return nil }
        return item.account
    }

    private func scrollTo(specificWalletAccount: SpecificWalletAccount) {
        guard let row = cellModels.firstIndex(where: {
            guard case .wallet(.account(let wallet, let account)) = $0 else { return false }
            return wallet.id == specificWalletAccount.walletId && account == specificWalletAccount.account
        }) else { return }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    @objc private func rowClicked(_ tableView: NSTableView) {
        guard validateUserActions() else { return }
        activateRow(at: tableView.clickedRow)
    }

    private func activateRow(at row: Int) {
        guard validateUserActions(), cellModels.indices.contains(row) else { return }
        switch cellModels[row] {
        case .manageWallets:
            tableView.deselectAll(nil)
            manageWallets()
        case .wallet(.account):
            toggleAccount(at: row)
        case .wallet, .approvalGuidance:
            break
        }
    }

    private func callCompletion(specificWalletAccounts: [SpecificWalletAccount]?) {
        guard validateUserActions(), specificWalletAccounts == nil || walletsManager.isStoreReady else { return }
        accountSelection.complete(accounts: specificWalletAccounts) {
            disableAccountSelectionControls()
            cancelMenuTracking()
            endAllSheets()
        }
    }

    func selectNetwork() {
        guard hasReadySelection, walletAccess.beginAction() else { return }
        guard canSelectEthereumNetwork else { return }
        showNetworksList()
    }

    private func showNetworksList() {
        guard let window = viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let networksList = NetworksListView(selectedNetwork: accountSelection.network) { [weak self] selectedNetwork in
            self?.completeNetworkSelection(selectedNetwork)
        }

        let popupWindow = makeHostingWindow(content: networksList, title: Strings.selectNetwork)
        window.beginSheet(popupWindow)
    }

    func completeNetworkSelection(_ selectedNetwork: EthereumNetwork?) {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        endAllSheets()
        guard validateSelectionActions(), let selectedNetwork else { return }
        selectNetwork(selectedNetwork)
    }

    func cancelOrDisconnect() {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        if walletsManager.isStoreReady && accountSelection.initiallyConnectedProviders.isEmpty == false {
            callCompletion(specificWalletAccounts: [])
        } else {
            callCompletion(specificWalletAccounts: nil)
        }
    }

    func submit() {
        guard hasReadySelection, viewIfLoaded?.window?.attachedSheet == nil, walletAccess.beginAction() else { return }
        if accountSelection.needsNetworkSelection {
            showNetworksList()
            return
        }
        guard accountSelection.canSubmitSelection() else { return }
        callCompletion(specificWalletAccounts: accountSelection.selectedAccounts.map { $0 })
    }

    private func selectNetwork(_ network: EthereumNetwork) {
        guard validateSelectionActions() else { return }
        accountSelection.network = network
        updateBottomButtons()
    }

    @objc private func manageWallets() {
        guard hasReadySelection, walletAccess.beginAction() else { return }
        guard !isOpeningWalletManagement else { return }
        isOpeningWalletManagement = true
        tableView.reloadData()
        managementTask = Task { [weak self, openWalletManagement] in
            defer { self?.isOpeningWalletManagement = false }
            guard self?.validateSelectionActions() == true, !Task.isCancelled else { return }
            let succeeded = await openWalletManagement()
            guard let self, !Task.isCancelled else { return }
            isOpeningWalletManagement = false
            guard validateSelectionActions() else { return }
            tableView.reloadData()
            if !succeeded {
                presentMessageAlert(Strings.somethingWentWrong, style: .informational)
            }
        }
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    func cancel() {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        callCompletion(specificWalletAccounts: nil)
    }

    @objc private func walletsChanged() {
        guard validateUserActions() else { return }
        if walletsManager.isStoreReady { validateSelectedAccounts() }
        updateLoadPresentation()
    }

    @objc private func walletLoadStateChanged() {
        guard validateUserActions() else { return }
        if !walletsManager.isStoreReady { cancelMenuTracking() }
        updateLoadPresentation()
    }

    private func updateLoadPresentation() {
        guard hasCurrentPresentation else { return }
        let scroll = tableView.enclosingScrollView
        let origin = scroll?.contentView.bounds.origin
        reloadHeader()
        updateBottomButtons()
        updateCellModels()
        tableView.reloadData()
        updateLoadStatus()
        if let scroll, let origin {
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func startLoadingIfNeeded() {
        switch walletsManager.loadState {
        case .idle, .loading: loadWallets(retry: false)
        case .ready, .failed: break
        }
    }

    private func updateLoadStatus() {
        guard hasCurrentPresentation else { return }
        list.updateLoadState(walletsManager, isLoading: loadTask != nil)
    }

    func retryWalletLoad() {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        loadWallets(retry: true)
    }

    private func loadWallets(retry: Bool) {
        guard validateUserActions(), loadTask == nil else { return }
        loadTask = Task { [weak self, walletsManager] in
            if retry { await walletsManager.reloadFromStore() }
            else { await walletsManager.start() }
            guard let self, !Task.isCancelled, validateUserActions() else { return }
            loadTask = nil
            updateLoadPresentation()
        }
        if retry { updateLoadStatus() }
    }

    private func validateSelectedAccounts() {
        let specificWalletAccounts = accountSelection.selectedAccounts
        for specificWalletAccount in specificWalletAccounts {
            if let wallet = wallets.first(where: { $0.id == specificWalletAccount.walletId }),
               wallet.accounts.contains(specificWalletAccount.account) {
                continue
            } else {
                accountSelection.selectedAccounts.remove(specificWalletAccount)
            }
        }
    }

    private func toggleAccount(at row: Int) {
        guard hasReadySelection, walletAccess.beginAction(), hasReadySelection,
              let wallet = walletForRow(row), let account = accountForRow(row),
              accountCanBeSelected(account) else { return }
        let item = SpecificWalletAccount(walletId: wallet.id, account: account)
        let previous = accountSelection.selectedAccounts.contains(item)
            ? item : accountSelection.selectedAccounts.first { $0.account.coin == account.coin }
        if let previous { accountSelection.selectedAccounts.remove(previous) }
        if previous != item { accountSelection.selectedAccounts.insert(item) }
        updateBottomButtons()

        tableView.enumerateAvailableRowViews { [self] view, index in
            guard let rowView = view as? AccountCellView, let wallet = walletForRow(index),
                  let account = accountForRow(index), account.coin == item.account.coin else { return }
            let identity = SpecificWalletAccount(walletId: wallet.id, account: account)
            if identity == item || identity == previous {
                configureAccount(rowView, wallet: wallet, account: account)
            }
        }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
    }

    private func configureAccount(_ row: AccountCellView, wallet: WalletSnapshot, account: WalletAccount) {
        let item = SpecificWalletAccount(walletId: wallet.id, account: account)
        row.setup(account: account, walletId: wallet.id, isSelected: accountSelection.selectedAccounts.contains(item),
                  isDisabled: !hasReadySelection || !accountCanBeSelected(account)) { [weak self] view in
            guard let self else { return }
            let index = tableView.row(for: view)
            guard walletForRow(index)?.hasSameAccountSource(as: wallet) == true, accountForRow(index) == item.account else { return }
            toggleAccount(at: index)
        }
    }

    private func accountCanBeSelected(_ account: WalletAccount) -> Bool {
        return accountSelection.coinType == nil || accountSelection.coinType == account.coin
    }
}

extension NativeAccountSelectionViewController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView as? AccountCellView)?.selectionButton?.isEnabled = false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard hasReadySelection, cellModels.indices.contains(row) else { return false }
        if case .manageWallets = cellModels[row] {
            return !isOpeningWalletManagement && self.tableView.isHandlingKeyDown
        }
        guard let account = accountForRow(row) else { return false }
        return self.tableView.isHandlingKeyDown && accountCanBeSelected(account)
    }
}

extension NativeAccountSelectionViewController: NSTableViewDataSource {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard !isRetired, cellModels.indices.contains(row) else { return nil }
        switch cellModels[row] {
        case .wallet(.account(let wallet, let account)):
            let rowView = tableView.reusableRow(AccountCellView())
            configureAccount(rowView, wallet: wallet, account: account)
            return rowView
        case .wallet(.mnemonicWalletHeader(let wallet)):
            let rowView = tableView.reusableRow(AccountsHeaderRowView())
            rowView.setup(walletName: ApplicationServices.shared.metadata.getWalletName(wallet: wallet), multicoinWallet: true, delegate: nil)
            return rowView
        case .wallet(.privateKeyWalletsHeader):
            let rowView = tableView.reusableRow(AccountsHeaderRowView())
            rowView.setup(walletName: nil, multicoinWallet: false, delegate: nil)
            return rowView
        case .manageWallets:
            let enabled = hasReadySelection && !isOpeningWalletManagement
            return tableView.walletRow(AccountOptionRow(title: Strings.manageWallets, isEnabled: enabled, compact: true) { [weak self] in
                self?.manageWallets()
            })
        case .approvalGuidance:
            return tableView.walletRow(AccountManagementGuidance())
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard !isRetired, cellModels.indices.contains(row) else { return tableView.rowHeight }
        switch cellModels[row] {
        case .wallet(.account): return 50
        case .wallet: return 27
        case .manageWallets: return 44
        case .approvalGuidance:
            let bounds = (Strings.manageWalletsToConnect as NSString).boundingRect(
                with: NSSize(width: max(1, tableView.bounds.width - 24), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)])
            return ceil(bounds.height) + 16
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { isRetired ? 0 : cellModels.count }
}

extension NativeAccountSelectionViewController: NativeApprovalReviewTeardown {
    func invalidateNativeApprovalReview() {
        loadTask?.cancel()
        loadTask = nil
        managementTask?.cancel()
        managementTask = nil
        guard isViewLoaded else { return }
        disableAccountSelectionControls()
        cancelMenuTracking()
        endAllSheets()
    }
}

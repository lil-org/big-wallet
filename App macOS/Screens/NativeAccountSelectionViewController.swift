import WalletDomain
import WalletAuthority
import WalletNetworking
import SwiftUI

final class NativeAccountSelectionViewController: WalletAccessViewController, NativeWalletProtectedContent, WalletDialog {
    private var isRetired = false
    let accountSelection: NativeAccountSelectionSession
    private let model: WalletListModel
    private let names: AccountNames
    private let networks: Networks
    private var walletsManager: WalletsManager { model.wallets }
    var openWalletManagement: @MainActor () async -> Bool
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
    private var hasActivePresentation: Bool { !isRetired && accountSelection.review.isActive && !accountSelection.hasCompleted }
    private var hasCurrentPresentation: Bool { hasActivePresentation && walletAccess.hasCurrentPresentation }
    private var hasReadySelection: Bool { hasCurrentPresentation && walletsManager.isStoreReady }
    private var canSelectEthereumNetwork: Bool { accountSelection.canSelectEthereumNetwork }

    init(
        accountSelection: NativeAccountSelectionSession,
        access: NativeWalletAccess,
        walletsManager: WalletsManager,
        names: AccountNames,
        networks: Networks,
        openWalletManagement: @escaping @MainActor () async -> Bool = DockAppLauncher.openDockApp
    ) {
        self.accountSelection = accountSelection
        presentation = AccountSelectionPresentation(mode: accountSelection.mode)
        model = WalletListModel(wallets: walletsManager, access: access, purpose: .selection)
        self.names = names
        self.networks = networks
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
        if isViewLoaded {
            tableView.reloadData()
            Window.clearText(in: view)
        }
    }

    isolated deinit { managementTask?.cancel() }

    override func loadView() {
        hostWalletScreen(size: WalletWindowSize.selection) {
            AccountsListView(list: list, retry: { [weak self] in self?.retryWalletLoad() }) {
                AccountSelectionHeader(presentation: presentation)
            } footer: {
                selectionActions
            }
        }
    }

    var selectionActions: AccountSelectionActions {
        AccountSelectionActions(presentation: presentation,
                                cancel: { [weak self] in self?.cancel() },
                                disconnect: { [weak self] in self?.disconnect() },
                                selectNetwork: { [weak self] in self?.selectNetwork() },
                                submit: { [weak self] in self?.submit() })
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
        model.observe { [weak self] change in
            guard let self, hasCurrentPresentation, change != .external else { return }
            if change == .availability, !walletsManager.isStoreReady { cancelMenuTracking() }
            updateLoadPresentation()
        }
        updateLoadPresentation()
        model.startLoadingIfNeeded()
        if let account = accountSelection.selectedAccounts.first { scrollTo(specificWalletAccount: account) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard hasCurrentPresentation else { return }
        reloadHeader()
        list.status = model.presentation().status
        model.startLoadingIfNeeded()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        model.cancelLoad()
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
        let accounts = accountSelection.selectedAccounts
        presentation.selection = hasReadySelection && !accounts.isEmpty
            ? .init(accounts: accounts, network: accountSelection.network) : nil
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
        presentation.selection = nil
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

    private func updateCellModels(_ state: WalletListModel.Presentation) {
        guard !isRetired else { return }
        cellModels = WalletAccountListRow.makeRows(sections: state.sections).map(CellModel.wallet)
        guard state.store.isStoreReady else { return }
        if !state.store.wallets.contains(where: { $0.accounts.contains(where: accountCanBeSelected) }) {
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
        let networksList = NetworksListView(selectedNetwork: accountSelection.network, networks: networks) { [weak self] selectedNetwork in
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

    func disconnect() {
        guard hasReadySelection, !accountSelection.initiallyConnectedProviders.isEmpty, walletAccess.beginAction() else { return }
        callCompletion(specificWalletAccounts: [])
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

    private func updateLoadPresentation() {
        guard hasCurrentPresentation else { return }
        let state = model.presentation()
        let scroll = tableView.enclosingScrollView
        let origin = scroll?.contentView.bounds.origin
        if state.store.isStoreReady { validateSelectedAccounts(in: state.store.wallets) }
        reloadHeader()
        updateBottomButtons()
        updateCellModels(state)
        tableView.reloadData()
        list.status = state.status
        if let scroll, let origin {
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func retryWalletLoad() {
        guard hasCurrentPresentation, list.status?.canRetry == true else { return }
        model.retry()
    }

    private func validateSelectedAccounts(in wallets: [WalletSnapshot]) {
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
        row.setup(account: account, name: names.account(wallet.id, account), isSelected: accountSelection.selectedAccounts.contains(item),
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
            rowView.setup(wallet: wallet, name: names.wallet(wallet))
            return rowView
        case .wallet(.privateKeyWalletsHeader):
            let rowView = tableView.reusableRow(AccountsHeaderRowView())
            rowView.setup(wallet: nil)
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
        model.retire()
        managementTask?.cancel()
        managementTask = nil
        guard isViewLoaded else { return }
        disableAccountSelectionControls()
        cancelMenuTracking()
        endAllSheets()
    }
}

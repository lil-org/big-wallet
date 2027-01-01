import WalletDomain
import WalletAuthority
// ∅ 2026 lil org

import SwiftUI
import SafariServices

extension WalletListEdits {
    func start(_ edit: Edit, in window: NSWindow, access: NativeWalletAccess,
               operation: @escaping @MainActor (WalletAccessSession) async throws -> Void) {
        start(edit, access: access, operation: operation) { [weak window] failure in
            guard let window else { return }
            if let accounts = window.contentViewController as? AccountsListViewController {
                accounts.walletEditDidFinish(failure: failure)
            } else if let failure, window.contentViewController is NativeWalletProtectedContent {
                let alert = NSAlert()
                alert.messageText = failure
                alert.addButton(withTitle: Strings.ok)
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }
}

final class AccountsListViewController: WalletAccessViewController, NativeWalletProtectedContent {

    private let model: WalletListModel
    private let services: WalletListServices
    private var walletsManager: WalletsManager { services.wallets }
    private var displayed: WalletListModel.Presentation?

    typealias Authentication = @MainActor (NSWindow?, AuthenticationReason, WalletAuthenticationChallenge) async -> WalletAuthenticationGrant?
    typealias Factory = @MainActor (NativeWalletAccess) -> AccountsListViewController
    private let authenticate: Authentication
    private let openExplorer: @MainActor (URL) -> Void
    private var makeAccounts: Factory {
        { [services, openExplorer, authenticate] access in
            AccountsListViewController(access: access, services: services, openExplorer: openExplorer, authenticate: authenticate)
        }
    }

    init(access: NativeWalletAccess, services: WalletListServices,
         openExplorer: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
         authenticate: @escaping Authentication = { await Window.authenticate(in: $0, reason: $1, challenge: $2).grant }) {
        self.openExplorer = openExplorer
        self.authenticate = authenticate
        self.services = services
        model = WalletListModel(wallets: services.wallets, access: access)
        super.init(access: access)
    }

    required init?(coder: NSCoder) { nil }

    private let customNetworkRecovery = CustomNetworkRecoveryState()
    private weak var customNetworkRecoverySheet: NSWindow?
    private var cellModels = [CellModel]()
    private var preferencesButton: NSButton?
    private let removal = WalletRemovalState()
    private weak var removalWarning: NSWindow?
    private var menuTask: Task<Void, Never>?
    private var safariPreferencesTask: Task<Void, Never>?
    private let walletCreation = WalletCreationState()
    private var deferredMutationFailures = [String]()
    private var windowEdits: WalletListEdits? {
        guard let owner = viewIfLoaded?.window?.windowController as? WalletWindowController,
              owner.walletAccess === walletAccess.controller else { return nil }
        return owner.walletEdits
    }
    private var isSavingName: Bool { windowEdits?.isSavingName == true }
    private var secretPresentation: NativeSecretAlertPresentation?
    private var exportWarning: (wallet: WalletSnapshot, confirm: NSButton)?
    private var isClosed = false
    var newWalletId: String?
    var getBackToRect: CGRect?

    private enum CellModel: Equatable {
        case wallet(WalletAccountListRow)
        case addAccountOption(AddAccountOption)
    }

    private struct AccountMenuTarget {
        let wallet: WalletSnapshot
        let account: WalletAccount
        let explorerURL: URL?
    }
    
    enum AddAccountOption: Equatable {
        case createNew, importExisting
        
        var title: String {
            switch self {
            case .createNew:
                return Strings.createNew
            case .importExisting:
                return Strings.importExisting
            }
        }
    }
    
    let list = AccountListPresentation()
    let addButton = NSButton(title: "+", target: nil, action: nil)
    var tableView: RightClickTableView { list.tableView }

    override func loadView() {
        addButton.font = .systemFont(ofSize: 29)
        addButton.bezelStyle = .inline
        addButton.isBordered = false
        addButton.focusRingType = .none
        addButton.setAccessibilityLabel(Strings.addWallet)
        addButton.target = self
        addButton.action = #selector(addButtonTapped(_:))
        addButton.menu = NSMenu()
        addButton.menu?.delegate = self
        setupPreferencesButtonIfNeeded()
        hostWalletScreen {
            AccountsListView(list: list, retry: { [weak self] in self?.retryWalletLoad() }) {
                WalletManagementHeader(preferences: preferencesButton, add: addButton)
            } footer: {
                EmptyView()
            }
        }
    }

    private var shouldShowPreferencesButton: Bool { CurrentApp.isDockApp }

    private var hasCurrentPresentation: Bool { !isClosed && walletAccess.hasCurrentPresentation }
    private var interaction: WalletListModel.Interaction {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive else { return .disabled }
        return walletCreation.isActive ? .publicOnly : .enabled
    }
    private var canStartWalletMutation: Bool { interaction == .enabled && walletsManager.isStoreReady }

    private func validateManagementActions() -> Bool { walletAccess.validateCurrentAccess() && hasCurrentPresentation }

    private func validateStoreActions() -> Bool { canStartWalletMutation && validateManagementActions() }
    private func validateExportActions() -> Bool { !customNetworkRecovery.isActive && validateManagementActions() && walletsManager.canExportWallets }

    func retire() {
        retireManagement()
    }

    private func retireManagement() {
        guard !isClosed else { return }
        isClosed = true
        model.retire()
        displayed = nil
        if isViewLoaded {
            closeManagement()
            list.status = nil
            cellModels.removeAll()
            tableView.reloadData()
            Window.clearText(in: view)
        }
        newWalletId = nil
        getBackToRect = nil
    }

    isolated deinit {
        secretPresentation?.invalidate()
        safariPreferencesTask?.cancel()
        cancelRemoval()
        menuTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard validateManagementActions() else { return }
        secretPresentation = NativeSecretAlertPresentation(
            validateSource: { [weak self] window in
                guard let self else { return false }
                return validateExportActions() && viewIfLoaded?.window === window && window.contentViewController === self
            },
            validateExport: { [weak self] secret in try await self?.walletsManager.validateCurrentExport(secret) == true },
            beginCopy: { [weak self] in self?.walletAccess.beginAction() == true }
        )
        (tableView.enclosingScrollView?.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isClosed, viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(rowClicked(_:))
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self
        tableView.menuSource = self
        tableView.keyboardActivation = { [weak self] in
            guard let self else { return }
            activateRow(at: tableView.selectedRow)
        }
        model.observe { [weak self] in self?.walletListChanged($0) }
        updateLoadPresentation(reloadRows: true)
        model.startLoadingIfNeeded()
    }
    
    override func viewDidAppear() {
        super.viewDidAppear()
        guard validateManagementActions() else { return }
        updateLoadPresentation()
        model.startLoadingIfNeeded()
        getBackToRectIfNeeded()
        blinkNewWalletCellIfNeeded()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        cancelCustomNetworkRecovery()
        model.cancelLoad()
        secretPresentation?.sourceWillDisappear()
    }

    private func reloadHeader() {
        addButton.isHidden = displayed?.store.wallets.isEmpty != false
        addButton.isEnabled = interaction == .enabled && displayed?.store.isStoreReady == true
        preferencesButton?.isHidden = !shouldShowPreferencesButton
        preferencesButton?.isEnabled = !customNetworkRecovery.isActive
        tableView.isEnabled = !customNetworkRecovery.isActive
    }

    private func setupPreferencesButtonIfNeeded() {
        guard shouldShowPreferencesButton else { return }

        let button = NSButton(title: Strings.bigWallet, target: self, action: #selector(preferencesButtonTapped(_:)))
        button.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: Strings.bigWallet)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        button.bezelStyle = .inline
        button.focusRingType = .none
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = Strings.bigWallet
        button.setAccessibilityLabel(Strings.bigWallet)

        let menu = NSMenu(title: Strings.bigWallet)
        menu.delegate = self
        button.menu = menu

        preferencesButton = button
    }
    
    @objc private func addButtonTapped(_ sender: NSButton) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        let menu = sender.menu
        let createItem = NSMenuItem(title: AddAccountOption.createNew.title, action: #selector(didClickCreateAccount), keyEquivalent: "")
        let importItem = NSMenuItem(title: AddAccountOption.importExisting.title, action: #selector(didClickImportAccount), keyEquivalent: "")
        importItem.target = self
        createItem.target = self
        menu?.addItem(createItem)
        menu?.addItem(.separator())
        menu?.addItem(importItem)
        
        menu?.popUp(positioning: nil, at: NSPoint(x: sender.bounds.maxX, y: sender.bounds.maxY), in: sender)
    }

    @objc private func preferencesButtonTapped(_ sender: NSButton) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        guard shouldShowPreferencesButton,
              let menu = sender.menu else { return }

        menu.addItem(preferencesMenuItem(title: Strings.enableSafariExtension, action: #selector(didClickEnableSafariExtension)))
        menu.addItem(preferencesMenuItem(title: Strings.repairCustomNetworks.withEllipsis, action: #selector(repairCustomNetworks)))
        menu.addItem(preferencesMenuItem(title: Strings.rateOnTheAppStore, action: #selector(didClickRateOnTheAppStore)))
        menu.addItem(.separator())
        menu.addItem(preferencesMenuItem(title: Strings.viewOnGithub, action: #selector(didClickViewOnGithub)))
        menu.addItem(preferencesMenuItem(title: Strings.dropUsALine, action: #selector(didClickDropUsALine)))
        menu.addItem(preferencesMenuItem(title: Strings.viewOnX, action: #selector(didClickViewOnX)))

        menu.popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: sender.bounds.maxY), in: sender)
    }

    private func preferencesMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private var canRepairCustomNetworks: Bool {
        interaction == .enabled && windowEdits?.hasPendingRemoval == false
    }

    @objc func repairCustomNetworks() {
        guard canRepairCustomNetworks,
              validateManagementActions(), walletAccess.beginAction(), let window = viewIfLoaded?.window,
              window.contentViewController === self, Window.isVisibleContentWindow(window), window.attachedSheet == nil else { return }
        customNetworkRecovery.start(
            access: walletAccess.controller, prepare: services.prepareRecovery, recover: services.recover,
            canPresent: { [weak self, weak window] in
                guard let self, let window, validateManagementActions() else { return false }
                return viewIfLoaded?.window === window && window.contentViewController === self &&
                    Window.isVisibleContentWindow(window) && window.attachedSheet == nil
            }
        ) { [weak self, weak window] event in
            guard let self else { return }
            switch event {
            case .confirm(let id):
                guard let window else { cancelCustomNetworkRecovery(); return }
                presentCustomNetworkConfirmation(in: window, id: id)
            case .finished(let outcome):
                if let outcome, let window { showMessageSheet(outcome.title, message: outcome.message, in: window) }
                updateLoadPresentation()
                if viewIfLoaded?.window?.attachedSheet == nil { showDeferredMutationFailures() }
            }
        }
        menuTask?.cancel()
        menuTask = nil
        cancelMenuTracking()
        cancelRemoval()
        secretPresentation?.invalidate()
        updateLoadPresentation()
    }

    private func presentCustomNetworkConfirmation(in window: NSWindow, id: UUID) {
        let alert = NSAlert()
        alert.messageText = Strings.resetCustomNetworks
        alert.informativeText = Strings.customNetworkRecoveryExplanation
        alert.alertStyle = .warning
        alert.addButton(withTitle: Strings.cancel)
        alert.addButton(withTitle: Strings.reset)
        customNetworkRecoverySheet = alert.window
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, customNetworkRecovery.confirmationID == id else { return }
            customNetworkRecoverySheet = nil
            let confirmed = response == .alertSecondButtonReturn && walletAccess.beginAction()
            customNetworkRecovery.respond(confirmed, id: id)
        }
    }

    private func showMessageSheet(_ title: String, message: String = "", in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: Strings.ok)
        alert.beginSheetModal(for: window) { [weak self] _ in self?.showDeferredMutationFailures() }
    }

    private func cancelCustomNetworkRecovery() {
        guard customNetworkRecovery.isActive else { return }
        customNetworkRecovery.cancel()
        let sheet = customNetworkRecoverySheet
        customNetworkRecoverySheet = nil
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .abort); sheet.orderOut(nil) }
        if isViewLoaded { updateLoadPresentation() }
        showDeferredMutationFailures()
    }

    @objc private func didClickCreateAccount() {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        let alert = NSAlert()
        alert.messageText = Strings.backUpNewWallet
        alert.informativeText = Strings.youWillSeeSecretWords
        alert.alertStyle = .critical
        alert.addButton(withTitle: Strings.ok)
        alert.addButton(withTitle: Strings.cancel)
        guard let id = walletCreation.beginConfirmation() else { return }
        presentAlert(alert) { [weak self] response in
            guard let self, walletCreation.isConfirming(id) else { return }
            guard validateManagementActions(), response == .alertFirstButtonReturn,
                  walletsManager.isStoreReady, walletAccess.beginAction() else {
                cancelWalletCreation(id: id)
                return
            }
            createNewAccountAndShowSecretWords(id: id)
        }
    }
    
    private func startWalletEdit(
        _ edit: WalletListEdits.Edit,
        _ operation: @escaping @MainActor (WalletAccessSession) async throws -> Void
    ) {
        guard validateManagementActions(), let window = viewIfLoaded?.window,
              window.contentViewController === self, let windowEdits else { return }
        windowEdits.start(edit, in: window, access: walletAccess, operation: operation)
    }

    fileprivate func walletEditDidFinish(failure: String?) {
        guard validateManagementActions() else { return }
        updateLoadPresentation()
        if let failure { reportMutationFailure(failure) }
    }

    private func reportMutationFailure(_ message: String) {
        guard validateManagementActions(), let window = viewIfLoaded?.window,
              window.contentViewController === self else { return }
        if customNetworkRecovery.isActive || walletCreation.isActive || exportWarning != nil || secretPresentation?.isActive == true {
            deferredMutationFailures.append(message)
        } else {
            showMessageSheet(message, in: window)
        }
    }

    private func showDeferredMutationFailures() {
        guard !customNetworkRecovery.isActive, !deferredMutationFailures.isEmpty else { return }
        let message = deferredMutationFailures.joined(separator: "\n")
        deferredMutationFailures.removeAll()
        Task { [weak self] in self?.reportMutationFailure(message) }
    }

    private func createNewAccountAndShowSecretWords(id: UUID) {
        guard let window = viewIfLoaded?.window, let presentation = secretPresentation,
              let token = presentation.begin(in: window, title: Strings.secretWords, onEnd: { [weak walletCreation] in
                  walletCreation?.backupEnded(id)
              }) else {
            cancelWalletCreation(id: id)
            return
        }
        walletCreation.confirm(id, store: walletsManager, access: walletAccess.controller) { [weak self, weak window] event in
            guard let self else { return }
            switch event {
            case .saved(let wallet):
                newWalletId = wallet.id
                blinkNewWalletCellIfNeeded()
            case .reveal(let wallet, let authorization):
                let backup = WalletBackupRequest(wallet: wallet)
                presentation.reveal(for: token, authorization: authorization,
                    canExport: { [walletsManager] in walletsManager.canExport(wallet) },
                    export: { [walletsManager] in try await backup.export(using: walletsManager, authorization: $0) })
            case .failed, .finished:
                presentation.invalidate(ifCurrent: token)
                updateCreationPresentation()
                if case .failed = event, let window, validateManagementActions(),
                   viewIfLoaded?.window === window, NSApp.isActive, window.isVisible, !window.isMiniaturized,
                   NativeSecretAlertPresentation.acceptsKeyWindow(NSApp.keyWindow, owner: window) {
                    showMessageSheet(Strings.somethingWentWrong, in: window)
                }
                showDeferredMutationFailures()
            }
        }
        updateCreationPresentation()
    }

    private func cancelWalletCreation(id: UUID) {
        guard walletCreation.isConfirming(id) else { return }
        walletCreation.cancel()
        updateCreationPresentation()
        showDeferredMutationFailures()
    }

    private func updateCreationPresentation() {
        guard isViewLoaded, hasCurrentPresentation else { return }
        updateLoadPresentation(reloadRows: true)
    }

    private func getBackToRectIfNeeded() {
        guard let rect = getBackToRect else { return }
        getBackToRect = nil
        tableView.scrollToVisible(rect)
    }
    
    private func blinkNewWalletCellIfNeeded() {
        guard let id = newWalletId else { return }
        newWalletId = nil
        let blinkIndexes = cellModels.enumerated().compactMap { index, model -> Int? in
            guard case .wallet(.account(let wallet, _)) = model, wallet.id == id else { return nil }
            return index
        }
        if let last = blinkIndexes.last { tableView.scrollRowToVisible(last) }
        for row in blinkIndexes {
            (tableView.rowView(atRow: row, makeIfNecessary: true) as? AccountCellView)?.blink()
        }
    }
    
    @objc private func didClickImportAccount() {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        guard let window = viewIfLoaded?.window?.windowController as? WalletWindowController else { return }
        let importViewController = ImportViewController(access: walletAccess, store: walletsManager, makeAccounts: makeAccounts)
        window.installProtectedContent(importViewController, access: walletAccess)
    }

    private func walletForRow(_ row: Int) -> WalletSnapshot? {
        guard cellModels.indices.contains(row), case .wallet(let item) = cellModels[row] else { return nil }
        return item.wallet
    }
    
    private func accountForRow(_ row: Int) -> WalletAccount? {
        guard cellModels.indices.contains(row), case .wallet(let item) = cellModels[row] else { return nil }
        return item.account
    }

    private func menuAccount(_ item: NSMenuItem) -> (wallet: WalletSnapshot, account: WalletAccount)? {
        guard item.isEnabled, item.target === self, let target = item.representedObject as? AccountMenuTarget,
              let wallet = walletsManager.walletsForDisplay.first(where: { $0.hasSameAccountSource(as: target.wallet) }),
              wallet.accounts.contains(target.account) else { return nil }
        return (wallet, target.account)
    }
    
    @objc private func didClickViewOnExplorer(_ sender: NSMenuItem) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        guard let url = (sender.representedObject as? AccountMenuTarget)?.explorerURL,
              let (wallet, account) = menuAccount(sender),
              walletsManager.canUsePublicAccount(account, wallet: wallet) else { return }
        openExplorer(url)
    }

    @objc private func didClickEnableSafariExtension() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        safariPreferencesTask?.cancel()
        safariPreferencesTask = Task { [weak self] in
            guard let self, !Task.isCancelled, validateManagementActions() else { return }
            do {
                try await SFSafariApplication.showPreferencesForExtension(withIdentifier: Identifiers.safariExtensionBundle)
            } catch {
                guard !Task.isCancelled, validateManagementActions() else { return }
                NSWorkspace.shared.open(URL.iosSafariGuide)
            }
        }
    }

    @objc private func didClickRateOnTheAppStore() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        ReviewRequster.didClickAppStoreReviewButton()
    }

    @objc private func didClickViewOnGithub() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        NSWorkspace.shared.open(URL.github)
    }

    @objc private func didClickDropUsALine() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        NSWorkspace.shared.open(URL.email)
    }

    @objc private func didClickViewOnX() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        NSWorkspace.shared.open(URL.x)
    }
    
    @objc private func didClickCopyAddress(_ sender: NSMenuItem) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        guard let (wallet, account) = menuAccount(sender),
              walletsManager.canUsePublicAccount(account, wallet: wallet) else { return }
        NSPasteboard.general.clearAndSetString(account.address)
    }

    @objc private func didClickRemoveWallet(_ sender: NSMenuItem) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        if let wallet = menuAccount(sender)?.wallet {
            beginRemoval(wallet: wallet)
        }
    }
    
    @objc private func didClickRemoveAccount(_ sender: NSMenuItem) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        guard let (wallet, account) = menuAccount(sender) else { return }
        
        beginRemoval(wallet: wallet, account: account)
    }

    private func beginRemoval(wallet: WalletSnapshot, account: WalletAccount? = nil) {
        guard removalWarning == nil, validateStoreActions(), walletsManager.canEdit(wallet) else { return }
        switch removal.begin(wallet: wallet, account: account) {
        case .perform(let edit):
            performWalletRemoval(edit)
        case .confirm(let confirmation):
            presentRemovalWarning(confirmation)
        }
    }

    private func presentRemovalWarning(_ confirmation: WalletRemovalState.Confirmation) {
        let alert = NSAlert()
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message ?? ""
        alert.alertStyle = .critical
        let approvedResponse: NSApplication.ModalResponse
        if confirmation.isLastAccount {
            let cancel = alert.addButton(withTitle: Strings.cancel)
            alert.addButton(withTitle: Strings.removeAnyway)
            alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
            approvedResponse = .alertSecondButtonReturn
        } else {
            alert.addButton(withTitle: Strings.removeAnyway)
            alert.addButton(withTitle: Strings.cancel)
            approvedResponse = .alertFirstButtonReturn
        }
        removalWarning = alert.window
        presentAlert(alert) { [weak self] response in
            guard let self, removal.isConfirming(confirmation) else { return }
            removalWarning = nil
            guard response == approvedResponse, validateStoreActions(), walletAccess.beginAction(),
                  let window = viewIfLoaded?.window else {
                removal.dismiss(confirmation)
                return
            }
            let previous = secretPresentation?.cancelAuthentication()
            removal.confirm(confirmation, credentials: walletAccess.controller.credentials, validate: { [weak self, weak window] in
                guard let self, let window else { return false }
                return viewIfLoaded?.window === window && validateStoreActions()
            }, authenticate: { [weak window, authenticate] challenge in
                if (window?.windowController as? WalletWindowController)?.currentAuthenticationSession != nil {
                    await previous?.value
                }
                guard !Task.isCancelled else { return nil }
                return await authenticate(window, .removeWallet, challenge)
            }, perform: { [weak self, weak window] edit in
                Window.activateWindow(window)
                self?.performWalletRemoval(edit)
            })
        }
    }

    private func cancelRemoval() {
        let warning = removalWarning
        removalWarning = nil
        removal.cancel()
        guard let warning else { return }
        if let parent = warning.sheetParent {
            parent.endSheet(warning, returnCode: .abort)
        } else if NSApp.modalWindow === warning {
            NSApp.stopModal(withCode: .abort)
        }
        warning.orderOut(nil)
    }

    private func performWalletRemoval(_ edit: WalletRemovalState.Edit) {
        startWalletEdit(.removal(edit.scope)) { [walletsManager] session in
            try await edit.apply(to: walletsManager, access: session)
        }
    }

    private func walletListChanged(_ change: WalletListModel.Change) {
        switch change {
        case .external:
            secretPresentation?.sourceDidChange()
        case .wallets, .names:
            if change == .wallets { secretPresentation?.sourceDidChange() }
            let scroll = tableView.enclosingScrollView
            let origin = scroll?.contentView.bounds.origin
            updateLoadPresentation(reloadRows: true)
            if let scroll, let origin {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        case .availability:
            if !walletsManager.isStoreReady {
                if secretPresentation?.isFinishingFailedValidation != true { secretPresentation?.invalidate() }
                cancelRemoval()
                cancelMenuTracking()
            }
            updateLoadPresentation()
        case .loading:
            updateLoadPresentation()
        }
    }

    private static func validateAuthentication(
        _ authorization: WalletAuthenticationGrant?,
        validateAccess: @MainActor () -> Bool
    ) -> WalletAuthenticationGrant? {
        guard let authorization else { return nil }
        guard !Task.isCancelled, validateAccess() else {
            authorization.invalidate()
            return nil
        }
        return authorization
    }

    private func updateLoadPresentation(reloadRows: Bool = false) {
        guard hasCurrentPresentation else { return }
        let state = model.presentation(creating: walletCreation.isConfirmed)
        displayed = state
        if let exportWarning { exportWarning.confirm.isEnabled = state.store.canExport(exportWarning.wallet) }
        reloadHeader()
        list.status = state.status
        if updateCellModels(state) || reloadRows {
            tableView.reloadData()
        } else {
            tableView.enumerateAvailableRowViews { [weak self] rowView, row in
                guard let self, let header = rowView as? AccountsHeaderRowView,
                      let wallet = walletForRow(row) else { return }
                configureHeader(header, for: wallet)
            }
        }
    }

    private func configureHeader(_ header: AccountsHeaderRowView, for wallet: WalletSnapshot) {
        guard let store = displayed?.store else { return }
        let actions = model.actions(for: wallet, in: store, interaction: interaction,
                                    savingName: isSavingName)
        header.setup(wallet: wallet, name: services.names.wallet(wallet), delegate: hasCurrentPresentation && store.isAvailable ? self : nil,
                     canEditAccounts: actions.canEdit, canExport: actions.canExport, canRename: actions.canRename)
    }

    func retryWalletLoad() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, list.status?.canRetry == true else { return }
        model.retry()
    }

    @objc private func didClickShowKey(_ sender: NSMenuItem) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        guard let wallet = menuAccount(sender)?.wallet else { return }
        warnBeforeShowingKey(.init(wallet: wallet))
    }
    
    private func editName(for wallet: WalletSnapshot, account: WalletAccount? = nil, initialName: String?) {
        guard !customNetworkRecovery.isActive, !walletCreation.isActive, validateManagementActions(),
              !isSavingName, walletsManager.canRename(wallet, account: account) else { return }
        presentNameEditor(for: wallet, account: account, initialName: initialName, placeholder: account?.croppedAddress ?? Strings.multicoinWallet) { [weak self] name in
            guard let self else { return }
            saveName(for: wallet, account: account) { [services] session in
                try await services.rename(wallet, account, name, session)
            }
        }
    }

    func saveName(for wallet: WalletSnapshot, account: WalletAccount? = nil,
                  _ operation: @escaping @MainActor (WalletAccessSession) async throws -> Void) {
        guard !customNetworkRecovery.isActive, !isSavingName, walletsManager.canRename(wallet, account: account) else { return }
        startWalletEdit(.rename) { [walletsManager] session in
            guard walletsManager.canRename(wallet, account: account) else { throw WalletsManager.Error.accountSourceChanged }
            try await operation(session)
        }
        updateLoadPresentation()
    }

    func presentNameEditor(for wallet: WalletSnapshot, account: WalletAccount? = nil,
                           initialName: String?, placeholder: String, save: @escaping (String) -> Void) {
        presentTextInputAlert(title: initialName == nil ? Strings.setName : Strings.editName,
                              initialText: initialName, placeholder: placeholder) { [weak self] newName in
            guard let self, let newName, hasCurrentPresentation,
                  viewIfLoaded?.window?.contentViewController === self, walletAccess.beginAction(),
                  newName != (initialName ?? "") else { return }
            guard walletsManager.canRename(wallet, account: account) else {
                presentMessageAlert(Strings.failedToSaveName, style: .informational)
                return
            }
            save(newName)
        }
    }

    @objc private func didClickEditAccountName(_ sender: NSMenuItem) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, !isSavingName, walletAccess.beginAction() else { return }
        guard let (wallet, account) = menuAccount(sender) else { return }
        editName(for: wallet, account: account, initialName: services.names.account(wallet.id, account))
    }
    
    @objc private func didClickShowSpecificPrivateKey(_ sender: NSMenuItem) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        guard let (wallet, account) = menuAccount(sender) else { return }
        warnBeforeShowingKey(.init(wallet: wallet, account: account))
    }
    
    private func warnBeforeShowingKey(_ backup: WalletBackupRequest) {
        let wallet = backup.wallet
        guard !walletCreation.isActive, validateManagementActions(), walletsManager.canExport(wallet) else { return }
        let alert = NSAlert()
        alert.messageText = backup.warning
        alert.alertStyle = .critical
        let confirm = alert.addButton(withTitle: Strings.iUnderstandTheRisks)
        alert.addButton(withTitle: Strings.cancel)
        exportWarning = (wallet, confirm)
        presentAlert(alert) { [weak self] response in
            guard let self else { return }
            exportWarning = nil
            guard response == .alertFirstButtonReturn, !walletCreation.isActive, validateManagementActions(),
                  walletsManager.canExport(wallet), walletAccess.beginAction(),
                  let window = viewIfLoaded?.window, let secretPresentation,
                  let token = secretPresentation.begin(in: window, title: backup.title,
                    onEnd: { [weak self] in self?.showDeferredMutationFailures() }) else {
                showDeferredMutationFailures()
                return
            }
            cancelRemoval()
            let canExport = { [walletsManager] in walletsManager.canExport(wallet) }
            secretPresentation.authenticateAndReveal(for: token, canExport: canExport, authenticate: { [weak self, weak window, walletsManager, authenticate] in
                let challenge = try await backup.makeChallenge(using: walletsManager)
                guard !Task.isCancelled, self != nil else { challenge.invalidate(); return nil }
                let result = await authenticate(window, backup.reason, challenge)
                let authorization = Self.validateAuthentication(result) { [weak self] in
                    self?.validateManagementActions() == true && canExport()
                }
                if authorization == nil { challenge.invalidate() }
                return authorization
            }, export: { [walletsManager] in try await backup.export(using: walletsManager, authorization: $0) })
        }
    }

    private func updateCellModels(_ state: WalletListModel.Presentation) -> Bool {
        let rows: [CellModel]
        if state.content == .noData {
            rows = [.addAccountOption(.createNew), .addAccountOption(.importExisting)]
        } else {
            rows = WalletAccountListRow.makeRows(sections: state.sections).map(CellModel.wallet)
        }
        let changed = rows != cellModels
        if changed {
            menuTask?.cancel()
            cancelMenuTracking()
        }
        cellModels = rows
        return changed
    }
    
    private func showMenuOnCellSelection(row: Int, click: NSPoint? = nil) {
        guard !isClosed else { return }
        menuTask?.cancel()
        menuTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
            guard let self, !Task.isCancelled, validateManagementActions(),
                  tableView.selectedRow == row, tableView.window != nil else { return }
            let bounds = tableView.rect(ofRow: row)
            let anchor = click ?? NSPoint(x: bounds.midX, y: bounds.midY)
            menuForRow(row)?.popUp(positioning: nil, at: anchor, in: tableView)
        }
    }

    private func cancelMenuTracking() {
        addButton.menu?.cancelTrackingWithoutAnimation()
        tableView.menu?.cancelTrackingWithoutAnimation()
        preferencesButton?.menu?.cancelTrackingWithoutAnimation()
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView as? AccountsHeaderRowView)?.cancelMenuTracking()
        }
    }

    @objc private func rowClicked(_ tableView: NSTableView) {
        guard validateManagementActions() else { return }
        if displayed?.content == .hasData,
           tableView.selectedRow >= 0,
           tableView.selectedRow != tableView.clickedRow {
            tableView.deselectAll(nil)
            return
        }
        let click = NSApp.currentEvent.map { event in
            let point = tableView.convert(event.locationInWindow, from: nil)
            return NSPoint(x: point.x + 1, y: point.y)
        }
        activateRow(at: tableView.clickedRow, click: click)
    }

    private func activateRow(at row: Int, click: NSPoint? = nil) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        guard cellModels.indices.contains(row) else { return }
        switch cellModels[row] {
        case .addAccountOption(let option):
            tableView.deselectAll(nil)
            switch option {
            case .createNew: didClickCreateAccount()
            case .importExisting: didClickImportAccount()
            }
        case .wallet(.account):
            guard tableView.selectedRow == row else { return }
            showMenuOnCellSelection(row: row, click: click)
        case .wallet:
            break
        }
    }

}

extension AccountsListViewController: TableViewMenuSource {
    
    func menuForRow(_ row: Int) -> NSMenu? {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, cellModels.indices.contains(row) else { return nil }
        guard let menu = tableView.menu else { return nil }

        guard let wallet = walletForRow(row), let account = accountForRow(row) else { return nil }

        menu.removeAllItems()
        menu.autoenablesItems = false
        let nameItem = NSMenuItem(title: account.coin.name, action: nil, keyEquivalent: "")
        menu.addItem(nameItem)
        menu.addItem(.separator())
        func add(_ title: String, action: Selector, enabled: Bool, explorerURL: URL? = nil) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = AccountMenuTarget(wallet: wallet, account: account, explorerURL: explorerURL)
            item.isEnabled = enabled
        }

        let actions = model.actions(for: wallet, account: account, in: walletsManager.listSnapshot,
                                    interaction: interaction, savingName: isSavingName)
        add(Strings.copyAddress, action: #selector(didClickCopyAddress(_:)), enabled: actions.canUseAddress)
        menu.addItem(.separator())
        for (name, url) in account.coin.explorersFor(address: account.address) {
            add(name, action: #selector(didClickViewOnExplorer(_:)), enabled: actions.canUseAddress, explorerURL: url)
        }

        menu.addItem(.separator())
        let nameActionTitle = services.names.account(wallet.id, account) == nil ? Strings.setName : Strings.editName
        add(nameActionTitle, action: #selector(didClickEditAccountName(_:)), enabled: actions.canRename)
        menu.addItem(.separator())
        add(actions.backupTitle, action: #selector(didClickShowKey(_:)), enabled: actions.canExport)
        if wallet.isMnemonic {
            add(Strings.showPrivateKey, action: #selector(didClickShowSpecificPrivateKey(_:)), enabled: actions.canExport)
        }
        add(actions.removalTitle, action: wallet.isMnemonic ? #selector(didClickRemoveAccount(_:)) : #selector(didClickRemoveWallet(_:)),
            enabled: actions.canEdit)
        return menu
    }
    
}

extension AccountsListViewController: AccountsHeaderDelegate {
    
    private func walletForHeader(_ sender: NSTableRowView) -> WalletSnapshot? {
        guard let source = (sender as? AccountsHeaderRowView)?.wallet,
              let wallet = walletForRow(tableView.row(for: sender)), wallet.hasSameAccountSource(as: source) else { return nil }
        return wallet
    }

    func didClickEditName(sender: NSTableRowView) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, !isSavingName, walletAccess.beginAction() else { return }
        guard let wallet = walletForHeader(sender) else { return }
        
        editName(for: wallet, initialName: services.names.wallet(wallet))
    }
    
    func didClickEditAccounts(sender: NSTableRowView) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        guard let window = viewIfLoaded?.window?.windowController as? WalletWindowController else { return }
        guard let wallet = walletForHeader(sender), walletsManager.canEdit(wallet) else { return }

        let editAccountsViewController = EditAccountsViewController(wallet: wallet, services: services, access: walletAccess,
                                                                   makeAccounts: makeAccounts)
        editAccountsViewController.getBackToRect = tableView.visibleRect
        window.installProtectedContent(editAccountsViewController, access: walletAccess)
    }
    
    func didClickShowSecretWords(sender: NSTableRowView) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        guard let wallet = walletForHeader(sender) else { return }
        warnBeforeShowingKey(.init(wallet: wallet))
    }
    
    func didClickRemoveWallet(sender: NSTableRowView) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        guard let wallet = walletForHeader(sender) else { return }
        beginRemoval(wallet: wallet)
    }
    
}

extension AccountsListViewController: NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }


    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isClosed,
              NSApp.currentEvent?.type == .keyDown,
              tableView.selectedRow >= 0,
              accountForRow(tableView.selectedRow) != nil else { return }
        showMenuOnCellSelection(row: tableView.selectedRow)
    }
    
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        guard !isClosed, cellModels.indices.contains(row) else { return false }
        if case .addAccountOption = cellModels[row] { return canStartWalletMutation && self.tableView.isHandlingKeyDown }
        guard accountForRow(row) != nil else { return false }
        return tableView.selectedRow < 0
    }
    
}

extension AccountsListViewController: NSTableViewDataSource {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard !isClosed, cellModels.indices.contains(row) else { return nil }
        switch cellModels[row] {
        case .wallet(.account(let wallet, let account)):
            let rowView = tableView.reusableRow(AccountCellView())
            rowView.setup(account: account, name: services.names.account(wallet.id, account), isSelected: false, isDisabled: false)
            return rowView
        case .wallet(.mnemonicWalletHeader(let wallet)):
            let rowView = tableView.reusableRow(AccountsHeaderRowView())
            configureHeader(rowView, for: wallet)
            return rowView
        case .wallet(.privateKeyWalletsHeader):
            let rowView = tableView.reusableRow(AccountsHeaderRowView())
            rowView.setup(wallet: nil)
            return rowView
        case .addAccountOption(let option):
            return tableView.walletRow(AccountOptionRow(title: option.title, isEnabled: canStartWalletMutation) { [weak self] in
                guard let self, cellModels.indices.contains(row), cellModels[row] == .addAccountOption(option) else { return }
                activateRow(at: row)
            })
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard !isClosed, cellModels.indices.contains(row) else { return tableView.rowHeight }
        return switch cellModels[row] {
        case .wallet(.account): 50
        case .wallet: 27
        case .addAccountOption: 44
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { isClosed ? 0 : cellModels.count }
}

extension AccountsListViewController {

    private func closeManagement() {
        walletCreation.cancel()
        deferredMutationFailures.removeAll()
        cancelCustomNetworkRecovery()
        model.cancelLoad()
        secretPresentation?.invalidate()
        safariPreferencesTask?.cancel()
        safariPreferencesTask = nil
        cancelMenuTracking()
        cancelRemoval()
        menuTask?.cancel()
        menuTask = nil
        endAllSheets()
    }

}

extension AccountsListViewController: NSMenuDelegate, NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(repairCustomNetworks) || canRepairCustomNetworks
    }
    
    func menuDidClose(_ menu: NSMenu) {
        if menu === addButton.menu {
            menu.removeAllItems()
        } else if let preferencesMenu = preferencesButton?.menu, menu === preferencesMenu {
            menu.removeAllItems()
        } else if menu === tableView.menu {
            tableView.deselectAll(nil)
        }
    }
    
}

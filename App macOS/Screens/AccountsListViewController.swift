import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa
import SafariServices

@MainActor
final class WalletWindowEdits {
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

    func start(_ edit: Edit, in window: NSWindow, access: NativeWalletAccess,
               operation: @escaping @MainActor (WalletAccessSession) async throws -> Void) {
        guard edit != .rename || !isSavingName else { return }
        let id = UUID()
        let task = Task { [weak self, weak window] in
            let failure: String?
            do {
                try Task.checkCancellation()
                let session = try access.requireCurrentAccess()
                try await operation(session)
                failure = nil
            } catch {
                failure = error is CancellationError ? nil : edit.failureMessage(for: error)
            }
            guard self?.pending.removeValue(forKey: id) != nil, !Task.isCancelled,
                  access.validateCurrentAccess(), let window else { return }
            if let accounts = window.contentViewController as? AccountsListViewController {
                accounts.walletEditDidFinish(failure: failure)
            } else if let failure, window.contentViewController is NativeWalletProtectedContent {
                let alert = NSAlert()
                alert.messageText = failure
                alert.addButton(withTitle: Strings.ok)
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
        pending[id] = (edit, task)
    }

    func cancelAll() {
        let previous = pending
        pending.removeAll()
        for item in previous.values { item.task.cancel() }
    }
}

class AccountsListViewController: NSViewController, NativeWalletProtectedContent {

    var walletsManager = ApplicationServices.shared.wallets
    var authenticate: @MainActor (NSWindow?, AuthenticationReason, WalletAuthenticationChallenge) async -> WalletAuthenticationGrant? = {
        await Window.authenticate(in: $0, reason: $1, challenge: $2).grant
    }
    var openExplorer: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    var prepareCustomNetworkRecovery: @MainActor (WalletAccessSession) async throws -> CustomNetworkRecovery? = {
        try await ApplicationServices.shared.prepareCustomNetworkRecovery(access: $0)
    }
    var recoverCustomNetworks: @MainActor (CustomNetworkRecovery, WalletAccessSession) async throws -> Void = {
        try await ApplicationServices.shared.recoverCustomNetworks($0, access: $1)
    }
    private let customNetworkRecovery = CustomNetworkRecoveryState()
    private weak var customNetworkRecoverySheet: NSWindow?
    let walletAccess: NativeWalletAccess
    private var cellModels = [CellModel]()
    private var preferencesButton: NSButton?
    private var loadTask: Task<Void, Never>?
    private let removal = WalletRemovalState()
    private weak var removalWarning: NSWindow?
    private var menuTask: Task<Void, Never>?
    private var safariPreferencesTask: Task<Void, Never>?
    private let walletCreation = WalletCreationState()
    private var deferredMutationFailures = [String]()
    private var windowEdits: WalletWindowEdits? {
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

    init(access: NativeWalletAccess) {
        walletAccess = access
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }
    
    private enum CellModel: Equatable {
        case wallet(WalletAccountListRow)
        case addAccountOption(AddAccountOption)
    }

    private struct AccountExplorer {
        let account: SpecificWalletAccount
        let url: URL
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
    
    var content: AccountsListView { view as! AccountsListView }
    private var addButton: NSButton { content.addButton }
    private var titleLabel: NSTextField { content.titleLabel }
    var tableView: RightClickTableView { content.tableView }

    override func loadView() {
        view = AccountsListView.load()
    }

    private var wallets: [WalletSnapshot] {
        return walletsManager.walletsForDisplay
    }

    private var shouldShowPreferencesButton: Bool { CurrentApp.isDockApp }

    private var hasCurrentPresentation: Bool { !isClosed && walletAccess.hasCurrentPresentation }
    private var canStartWalletMutation: Bool {
        hasCurrentPresentation && !customNetworkRecovery.isActive && !walletCreation.isActive && walletsManager.isStoreReady
    }

    private func validateManagementActions() -> Bool { walletAccess.validateCurrentAccess() && hasCurrentPresentation }

    private func validateStoreActions() -> Bool { canStartWalletMutation && validateManagementActions() }
    private func validateExportActions() -> Bool { !customNetworkRecovery.isActive && validateManagementActions() && walletsManager.canExportWallets }

    func retire() {
        retireManagement()
    }

    private func retireManagement() {
        guard !isClosed else { return }
        isClosed = true
        if isViewLoaded {
            closeManagement()
            cellModels.removeAll()
            tableView.reloadData()
            Window.clearText(in: view)
        }
        newWalletId = nil
        getBackToRect = nil
        NotificationCenter.default.removeObserver(self)
    }

    isolated deinit {
        loadTask?.cancel()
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
        addButton.target = self
        addButton.action = #selector(addButtonTapped(_:))
        addButton.menu = NSMenu()
        addButton.menu?.delegate = self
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
        content.accountsListBottomConstraint.constant = 0
        content.bottomButtonsStackView.isHidden = true
        content.networkButton.isHidden = true
        content.primaryButton.isEnabled = false
        setupPreferencesButtonIfNeeded()
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged(_:)), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged(_:)), name: .walletDisplayNamesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletStoreChanged), name: .walletStoreChanged, object: walletsManager)
        NotificationCenter.default.addObserver(self, selector: #selector(walletLoadStateChanged), name: .walletsLoadStateChanged, object: walletsManager)
        updateLoadPresentation(reloadRows: true)
        startLoadingIfNeeded()
    }
    
    override func viewDidAppear() {
        super.viewDidAppear()
        guard validateManagementActions() else { return }
        updateLoadPresentation()
        startLoadingIfNeeded()
        getBackToRectIfNeeded()
        blinkNewWalletCellIfNeeded()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        cancelCustomNetworkRecovery()
        loadTask?.cancel()
        loadTask = nil
        secretPresentation?.sourceWillDisappear()
    }

    private func reloadHeader() {
        titleLabel.stringValue = Strings.wallets
        addButton.isHidden = wallets.isEmpty
        addButton.isEnabled = canStartWalletMutation
        preferencesButton?.isHidden = !shouldShowPreferencesButton
        preferencesButton?.isEnabled = !customNetworkRecovery.isActive
        tableView.isEnabled = !customNetworkRecovery.isActive
        content.titleLabelTopConstraint.constant = 8
        content.websiteNameStackView.isHidden = true
    }

    private func setupPreferencesButtonIfNeeded() {
        guard shouldShowPreferencesButton else { return }

        let button = NSButton(image: Images.preferences.with(pointSize: 18, weight: .regular) ?? Images.preferences,
                              target: self,
                              action: #selector(preferencesButtonTapped(_:)))
        button.bezelStyle = .inline
        button.focusRingType = .none
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = Strings.bigWallet
        button.translatesAutoresizingMaskIntoConstraints = false

        let menu = NSMenu(title: Strings.bigWallet)
        menu.delegate = self
        button.menu = menu

        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            button.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 35),
            button.heightAnchor.constraint(equalToConstant: 34)
        ])
        preferencesButton = button
    }
    
    @IBAction func addButtonTapped(_ sender: NSButton) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        let menu = sender.menu
        let createItem = NSMenuItem(title: AddAccountOption.createNew.title, action: #selector(didClickCreateAccount), keyEquivalent: "")
        let importItem = NSMenuItem(title: AddAccountOption.importExisting.title, action: #selector(didClickImportAccount), keyEquivalent: "")
        importItem.target = self
        createItem.target = self
        menu?.addItem(createItem)
        menu?.addItem(.separator())
        menu?.addItem(importItem)
        
        var origin = sender.frame.origin
        origin.x += sender.frame.width
        origin.y += sender.frame.height
        menu?.popUp(positioning: nil, at: origin, in: view)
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

        var origin = sender.frame.origin
        origin.y += sender.frame.height
        menu.popUp(positioning: nil, at: origin, in: view)
    }

    private func preferencesMenuItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private var canRepairCustomNetworks: Bool {
        hasCurrentPresentation && !customNetworkRecovery.isActive && !walletCreation.isActive &&
            windowEdits?.hasPendingRemoval == false
    }

    @objc func repairCustomNetworks() {
        guard canRepairCustomNetworks,
              validateManagementActions(), walletAccess.beginAction(), let window = viewIfLoaded?.window,
              window.contentViewController === self, Window.isVisibleContentWindow(window), window.attachedSheet == nil else { return }
        customNetworkRecovery.start(
            access: walletAccess.controller, prepare: prepareCustomNetworkRecovery, recover: recoverCustomNetworks,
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
                if hasCurrentPresentation { reloadHeader() }
                if viewIfLoaded?.window?.attachedSheet == nil { showDeferredMutationFailures() }
            }
        }
        menuTask?.cancel()
        menuTask = nil
        cancelMenuTracking()
        cancelRemoval()
        secretPresentation?.invalidate()
        if hasCurrentPresentation { reloadHeader() }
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
        if hasCurrentPresentation, isViewLoaded { reloadHeader() }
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
        _ edit: WalletWindowEdits.Edit,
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
                presentation.reveal(for: token, authorization: authorization,
                    canExport: { [walletsManager] in walletsManager.canExport(wallet) },
                    export: secretExport(wallet: wallet, specificAccount: nil))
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
        reloadHeader()
        updateLoadStatus()
        tableView.reloadData()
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
        let importViewController = ImportViewController.with(access: walletAccess)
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
        guard let target = item.representedObject as? SpecificWalletAccount ??
                (item.representedObject as? AccountExplorer)?.account,
              let wallet = wallets.first(where: { $0.id == target.walletId }),
              wallet.hasAccountMatching(target.account) else { return nil }
        return (wallet, target.account)
    }
    
    @objc private func didClickViewOnExplorer(_ sender: NSMenuItem) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        guard let explorer = sender.representedObject as? AccountExplorer,
              let (wallet, account) = menuAccount(sender),
              walletsManager.canUsePublicAccount(account, wallet: wallet) else { return }
        openExplorer(explorer.url)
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
        guard removalWarning == nil, validateStoreActions() else { return }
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
            removal.confirm(confirmation, credentials: ApplicationServices.shared.credentials, validate: { [weak self, weak window] in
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

    @objc private func walletStoreChanged() {
        secretPresentation?.sourceDidChange()
    }

    @objc private func walletsChanged(_ notification: Notification) {
        guard validateManagementActions() else { return }
        if notification.name == .walletsChanged { secretPresentation?.sourceDidChange() }
        let scroll = tableView.enclosingScrollView
        let origin = scroll?.contentView.bounds.origin
        updateLoadPresentation(reloadRows: true)
        if let scroll, let origin {
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    @objc private func walletLoadStateChanged() {
        guard validateManagementActions() else { return }
        if !walletsManager.isStoreReady {
            if secretPresentation?.isFinishingFailedValidation != true { secretPresentation?.invalidate() }
            cancelRemoval()
            cancelMenuTracking()
        }
        updateLoadPresentation()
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
        if let exportWarning { exportWarning.confirm.isEnabled = walletsManager.canExport(exportWarning.wallet) }
        reloadHeader()
        updateLoadStatus()
        if updateCellModels() || reloadRows {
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
        header.setup(walletName: ApplicationServices.shared.metadata.getWalletName(wallet: wallet),
            multicoinWallet: true, delegate: hasCurrentPresentation && walletsManager.canExportWallets ? self : nil,
            canEditAccounts: !walletCreation.isActive && walletsManager.isStoreReady,
            canExport: !walletCreation.isActive && walletsManager.canExport(wallet),
            canRename: !walletCreation.isActive && !isSavingName && walletsManager.canRename(wallet))
    }

    private func startLoadingIfNeeded() {
        switch walletsManager.loadState {
        case .idle, .loading: loadWallets(retry: false)
        case .ready, .failed: break
        }
    }

    @objc private func retryWalletLoad() {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, walletAccess.beginAction() else { return }
        loadWallets(retry: true)
    }

    private func updateLoadStatus() {
        content.updateLoadState(walletsManager, isLoading: loadTask != nil, isCreating: walletCreation.isConfirmed,
            offersRecovery: walletsManager.offersWalletRecovery) { [weak self] in self?.retryWalletLoad() }
    }

    private func loadWallets(retry: Bool) {
        guard validateManagementActions(), loadTask == nil else { return }
        loadTask = Task { [weak self, walletsManager] in
            if retry { await walletsManager.reloadFromStore() }
            else { await walletsManager.start() }
            guard let self, !Task.isCancelled, validateManagementActions() else { return }
            loadTask = nil
            updateLoadPresentation()
        }
        if retry { updateLoadStatus() }
    }
    
    @objc private func didClickShowKey(_ sender: NSMenuItem) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        guard let wallet = menuAccount(sender)?.wallet else { return }
        warnBeforeShowingKey(wallet: wallet, specificAccount: nil)
    }
    
    private func editName(for wallet: WalletSnapshot, account: WalletAccount? = nil, initialName: String?) {
        guard !customNetworkRecovery.isActive, !walletCreation.isActive, validateManagementActions(),
              !isSavingName, walletsManager.canRename(wallet, account: account) else { return }
        presentNameEditor(for: wallet, account: account, initialName: initialName, placeholder: account?.croppedAddress ?? Strings.multicoinWallet) { [weak self] name in
            self?.saveName(for: wallet, account: account) { session in
                try await ApplicationServices.shared.rename(wallet, account: account, to: name, access: session)
            }
        }
    }

    func saveName(for wallet: WalletSnapshot, account: WalletAccount? = nil,
                  _ operation: @escaping @MainActor (WalletAccessSession) async throws -> Void) {
        guard !customNetworkRecovery.isActive, !isSavingName, walletsManager.canRename(wallet, account: account) else { return }
        startWalletEdit(.rename, operation)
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
        editName(for: wallet, account: account, initialName: account.name(walletId: wallet.id))
    }
    
    @objc private func didClickShowSpecificPrivateKey(_ sender: NSMenuItem) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        guard let (wallet, account) = menuAccount(sender) else { return }
        warnBeforeShowingKey(wallet: wallet, specificAccount: account)
    }
    
    private func warnBeforeShowingKey(wallet: WalletSnapshot, specificAccount: WalletAccount?) {
        guard !walletCreation.isActive, validateManagementActions(), walletsManager.canExport(wallet) else { return }
        let alert = NSAlert()
        let showingMnemonic = wallet.isMnemonic && specificAccount == nil
        alert.messageText = showingMnemonic ? Strings.secretWordsGiveFullAccess : Strings.privateKeyGivesFullAccess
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
                  let token = secretPresentation.begin(in: window, title: showingMnemonic ? Strings.secretWords : Strings.privateKey,
                    onEnd: { [weak self] in self?.showDeferredMutationFailures() }) else {
                showDeferredMutationFailures()
                return
            }
            cancelRemoval()
            let reason: AuthenticationReason = showingMnemonic ? .showSecretWords : .showPrivateKey
            let canExport = { [walletsManager] in walletsManager.canExport(wallet) }
            secretPresentation.authenticateAndReveal(for: token, canExport: canExport, authenticate: { [weak self, weak window, walletsManager, authenticate] in
                let challenge = try await walletsManager.makeExportChallenge(
                    wallet: wallet, account: specificAccount, kind: showingMnemonic ? .mnemonic : .privateKey
                )
                guard !Task.isCancelled, self != nil else { challenge.invalidate(); return nil }
                let result = await authenticate(window, reason, challenge)
                let authorization = Self.validateAuthentication(result) { [weak self] in
                    self?.validateManagementActions() == true && canExport()
                }
                if authorization == nil { challenge.invalidate() }
                return authorization
            }, export: secretExport(wallet: wallet, specificAccount: specificAccount))
        }
    }

    private func secretExport(wallet: WalletSnapshot, specificAccount: WalletAccount?) -> NativeSecretAlertPresentation.Export {
        let walletsManager = walletsManager
        return { authorization in
            if wallet.isMnemonic && specificAccount == nil {
                return try await walletsManager.exportMnemonic(wallet: wallet, authorization: authorization)
            }
            return try await walletsManager.exportPrivateKey(wallet: wallet, account: specificAccount, authorization: authorization)
        }
    }

    private func updateCellModels() -> Bool {
        let rows: [CellModel]
        if wallets.isEmpty {
            rows = walletsManager.isStoreReady ? [.addAccountOption(.createNew), .addAccountOption(.importExisting)] : []
        } else {
            rows = WalletAccountListRow.makeRows(wallets: wallets).map(CellModel.wallet)
        }
        let changed = rows != cellModels
        if changed {
            menuTask?.cancel()
            cancelMenuTracking()
        }
        cellModels = rows
        return changed
    }
    
    private func showMenuOnCellSelection(row: Int) {
        guard !isClosed else { return }
        menuTask?.cancel()
        menuTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
            guard let self, !Task.isCancelled, validateManagementActions(),
                  tableView.selectedRow == row else { return }
            var point = NSEvent.mouseLocation
            point.x += 1
            menuForRow(row)?.popUp(positioning: nil, at: point, in: nil)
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
        if !wallets.isEmpty,
           tableView.selectedRow >= 0,
           tableView.selectedRow != tableView.clickedRow {
            tableView.deselectAll(nil)
            return
        }
        activateRow(at: tableView.clickedRow)
    }

    private func activateRow(at row: Int) {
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
            showMenuOnCellSelection(row: row)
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
        let permitsPublicActions = walletsManager.canUsePublicAccount(account, wallet: wallet)
        let copy = NSMenuItem(title: Strings.copyAddress, action: #selector(didClickCopyAddress(_:)), keyEquivalent: "")
        copy.isEnabled = permitsPublicActions
        menu.addItem(copy)
        menu.addItem(.separator())
        let target = SpecificWalletAccount(walletId: wallet.id, account: account)
        for (name, url) in account.coin.explorersFor(address: account.address) {
            let menuItem = NSMenuItem(title: name, action: #selector(didClickViewOnExplorer(_:)), keyEquivalent: "")
            menuItem.representedObject = AccountExplorer(account: target, url: url)
            menuItem.isEnabled = permitsPublicActions
            menu.addItem(menuItem)
        }
        
        menu.addItem(.separator())
        let currentName = account.name(walletId: wallet.id)
        let nameActionTitle = currentName == nil ? Strings.setName : Strings.editName
        let rename = NSMenuItem(title: nameActionTitle, action: #selector(didClickEditAccountName(_:)), keyEquivalent: "")
        rename.isEnabled = !walletCreation.isActive && !isSavingName && walletsManager.canRename(wallet, account: account)
        menu.addItem(rename)
        menu.addItem(.separator())
        let showKey = NSMenuItem(title: wallet.isMnemonic ? Strings.showSecretWords : Strings.showPrivateKey, action: #selector(didClickShowKey(_:)), keyEquivalent: "")
        showKey.isEnabled = !walletCreation.isActive && walletsManager.canExport(wallet)
        menu.addItem(showKey)
        
        if wallet.isMnemonic {
            let showPrivateKey = NSMenuItem(title: Strings.showPrivateKey, action: #selector(didClickShowSpecificPrivateKey(_:)), keyEquivalent: "")
            showPrivateKey.isEnabled = showKey.isEnabled
            menu.addItem(showPrivateKey)
        }
        let remove = NSMenuItem(title: wallet.isMnemonic ? Strings.removeAccount : Strings.removeWallet,
            action: wallet.isMnemonic ? #selector(didClickRemoveAccount(_:)) : #selector(didClickRemoveWallet(_:)), keyEquivalent: "")
        remove.isEnabled = canStartWalletMutation
        menu.addItem(remove)
        for item in menu.items where item.action != nil && item.representedObject == nil {
            item.representedObject = target
        }
        return menu
    }
    
}

extension AccountsListViewController: AccountsHeaderDelegate {
    
    func didClickEditName(sender: NSTableRowView) {
        guard hasCurrentPresentation, !customNetworkRecovery.isActive, !isSavingName, walletAccess.beginAction() else { return }
        let row = tableView.row(for: sender)
        guard let wallet = walletForRow(row) else { return }
        
        editName(for: wallet, initialName: ApplicationServices.shared.metadata.getWalletName(wallet: wallet))
    }
    
    func didClickEditAccounts(sender: NSTableRowView) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        guard let window = viewIfLoaded?.window?.windowController as? WalletWindowController else { return }
        let row = tableView.row(for: sender)
        guard let wallet = walletForRow(row) else { return }
        
        let editAccountsViewController = EditAccountsViewController.with(access: walletAccess)
        editAccountsViewController.walletsManager = walletsManager
        editAccountsViewController.wallet = wallet
        editAccountsViewController.getBackToRect = tableView.visibleRect
        window.installProtectedContent(editAccountsViewController, access: walletAccess)
    }
    
    func didClickShowSecretWords(sender: NSTableRowView) {
        guard validateExportActions(), walletAccess.beginAction() else { return }
        let row = tableView.row(for: sender)
        guard let wallet = walletForRow(row) else { return }
        warnBeforeShowingKey(wallet: wallet, specificAccount: nil)
    }
    
    func didClickRemoveWallet(sender: NSTableRowView) {
        guard canStartWalletMutation, walletAccess.beginAction() else { return }
        let row = tableView.row(for: sender)
        guard let wallet = walletForRow(row) else { return }
        beginRemoval(wallet: wallet)
    }
    
}

extension AccountsListViewController: NSTableViewDelegate {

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
            let rowView = tableView.makeViewOfType(AccountCellView.self)
            rowView.setup(account: account, walletId: wallet.id, isSelected: false, isDisabled: false)
            return rowView
        case .wallet(.mnemonicWalletHeader(let wallet)):
            let rowView = tableView.makeViewOfType(AccountsHeaderRowView.self)
            configureHeader(rowView, for: wallet)
            return rowView
        case .wallet(.privateKeyWalletsHeader):
            let rowView = tableView.makeViewOfType(AccountsHeaderRowView.self)
            rowView.setup(walletName: nil, multicoinWallet: false, delegate: nil)
            return rowView
        case .addAccountOption(let option):
            let rowView = tableView.makeViewOfType(AddAccountOptionCellView.self)
            rowView.setup(title: option.title, isEnabled: canStartWalletMutation)
            return rowView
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
        loadTask?.cancel()
        loadTask = nil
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

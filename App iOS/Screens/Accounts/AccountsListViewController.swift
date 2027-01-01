import WalletDomain
import WalletAuthority
// ∅ 2026 lil org

import SwiftUI
import UIKit

final class AccountsListViewController: WalletAccessViewController {
    private let services: WalletListServices
    private let model: WalletListModel
    private let edits = WalletListEdits()
    private var displayed: WalletListModel.Presentation?
    private var sections: [WalletAccountSection] { displayed?.sections ?? [] }
    private var walletsManager: WalletsManager { services.wallets }

    let presentation = AccountsListPresentation()
    let tableView = WalletActivityTableView()
    typealias Authentication = @MainActor (UIViewController, String, String?, WalletAuthenticationChallenge) async -> WalletAuthenticationGrant?
    private let sceneNotifications: NotificationCenter
    private let sceneActivationState: @MainActor (UIWindowScene) -> UIScene.ActivationState
    private let authenticate: Authentication

    init(access: NativeWalletAccess, services: WalletListServices,
         sceneNotifications: NotificationCenter = .default,
         sceneActivationState: @escaping @MainActor (UIWindowScene) -> UIScene.ActivationState = { $0.activationState },
         authenticate: Authentication? = nil) {
        self.sceneNotifications = sceneNotifications
        self.sceneActivationState = sceneActivationState
        self.services = services
        model = WalletListModel(wallets: services.wallets, access: access)
        self.authenticate = authenticate ?? { [credentials = access.controller.credentials] controller, reason, passwordReason, challenge in
            await LocalAuthentication.authorize(reason: reason, presentPasswordAlertFrom: { controller },
                passwordReason: passwordReason, challenge: challenge, credentials: credentials)
        }
        super.init(access: access)
    }

    required init?(coder: NSCoder) { nil }

    private let customNetworkRecovery = CustomNetworkRecoveryState()
    private weak var customNetworkRecoveryAlert: UIAlertController?
    private var authenticationTask: Task<Void, Never>?
    private var keyExportTask: Task<Void, Never>?
    let removal = WalletRemovalState()
    private weak var removalWarning: UIAlertController?
    private var isMutatingWallet: Bool { edits.hasPendingRemoval }
    private let walletCreation = WalletCreationState()
    private var backupID: UUID?
    private var canStartWalletAction: Bool {
        !isMutatingWallet && !walletCreation.isActive && backupID == nil && !customNetworkRecovery.isActive
    }
    private weak var pendingNameSaveFailureScene: UIWindowScene?
    private var isVisible = false
    private weak var walletActionSheet: UIAlertController?
    private var walletActions: (wallet: WalletSnapshot, account: WalletAccount?, store: [UIAlertAction], names: [UIAlertAction], exports: [UIAlertAction])?
    private weak var secretScene: UIWindowScene?
    private(set) lazy var secretPresentation = SecretAlertPresentation(
        validateSource: { [weak self] in self?.validateSecretPresentation() == true },
        validateExport: { [weak self] secret in try await self?.walletsManager.validateCurrentExport(secret) == true },
        beginCopy: { [weak self] in self?.beginWalletAction() == true }
    )

    private func canPresent(in scene: UIWindowScene?) -> Bool {
        guard validateCurrentAccess(), isVisible, let currentScene = viewIfLoaded?.window?.windowScene,
              sceneActivationState(currentScene) == .foregroundActive, scene == nil || currentScene === scene else { return false }
        return !isBeingDismissed && !isMovingFromParent &&
            navigationController?.isBeingDismissed != true
    }

    func validateSecretPresentation() -> Bool {
        !customNetworkRecovery.isActive && canPresent(in: secretScene) && walletsManager.canExportWallets
    }

    private var preferencesItem: UIBarButtonItem?
    private var addWalletItem: UIBarButtonItem?

    isolated deinit {
        keyExportTask?.cancel()
        authenticationTask?.cancel()
        if sceneNotifications !== NotificationCenter.default { sceneNotifications.removeObserver(self) }
        NotificationCenter.default.removeObserver(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        cancelCustomNetworkRecovery()
        setNameFailureVisible(false)
        invalidateSecretPresentation()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let leaving = isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true
        if leaving {
            edits.cancelAll()
            pendingNameSaveFailureScene = nil
        }
        if leaving || view.window == nil {
            model.cancelLoad()
            walletCreation.cancel()
            cancelAuthenticationAndSecretPresentation()
            edits.cancelRemovals()
        }
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return screenshotMode ? true : super.prefersHomeIndicatorAutoHidden
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard hasCurrentWalletPresentation else { return }

        view.backgroundColor = .systemBackground
        tableView.accessibilityInteraction = { [weak self] in self?.beginWalletAction() == true }
        tableView.delegate = self
        tableView.dataSource = self
        isModalInPresentation = true
        let addItem = UIBarButtonItem(barButtonSystemItem: .add, target: self, action: #selector(addWallet))
        let preferencesItem = UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain, target: self, action: #selector(preferencesButtonTapped))
        addItem.accessibilityLabel = Strings.addWallet
        preferencesItem.accessibilityLabel = Strings.bigWallet
        self.addWalletItem = addItem
        self.preferencesItem = preferencesItem
        navigationItem.rightBarButtonItems = [addItem, preferencesItem]
        reloadData()
        hostWalletScreen {
            AccountsListScreen(presentation: presentation, table: tableView,
                               addWallet: { [weak self] in self?.addWallet() },
                               retry: { [weak self] in self?.retryWalletLoad() })
        }
        model.observe { [weak self] in self?.walletListChanged($0) }
        model.startLoadingIfNeeded()
        sceneNotifications.addObserver(self, selector: #selector(sceneActivated(_:)), name: UIScene.didActivateNotification, object: nil)
        sceneNotifications.addObserver(self, selector: #selector(secretSceneDeactivated(_:)), name: UIScene.willDeactivateNotification, object: nil)
        sceneNotifications.addObserver(self, selector: #selector(secretSceneExited(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        sceneNotifications.addObserver(self, selector: #selector(secretSceneExited(_:)), name: UIScene.didDisconnectNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(secretProtectedDataUnavailable), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard hasCurrentWalletPresentation else { return }
        isVisible = true
        updateWalletMutationPresentation()
        reloadData()
        model.startLoadingIfNeeded()
        showPendingNameSaveFailure()
    }

    @objc private func sceneActivated(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene, scene === pendingNameSaveFailureScene else { return }
        showPendingNameSaveFailure()
    }

    override func walletAccessDidLock() {
        super.walletAccessDidLock()
        isVisible = false
        walletCreation.cancel()
        cancelCustomNetworkRecovery()
        cancelAuthenticationAndSecretPresentation()
        edits.cancelAll()
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        model.retire()
        walletActions = nil
        walletActionSheet = nil
        displayed = nil
        tableView.reloadData()
    }

    private func entry(at indexPath: IndexPath) -> WalletAccountSection.Entry? {
        guard sections.indices.contains(indexPath.section) else { return nil }
        let entries = sections[indexPath.section].entries
        return entries.indices.contains(indexPath.row) ? entries[indexPath.row] : nil
    }

    private func walletListChanged(_ change: WalletListModel.Change) {
        switch change {
        case .wallets: secretPresentation.sourceDidChange()
        case .availability:
            if !walletsManager.isStoreReady && !secretPresentation.isFinishingFailedValidation {
                cancelAuthenticationAndSecretPresentation()
            }
        case .names, .loading: break
        case .external: return
        }
        guard hasCurrentWalletPresentation else { return }
        reloadData()
    }

    private func updateDataState(_ state: WalletListModel.Presentation) {
        presentation.state = state.content
        presentation.canRetryLoad = state.canRetry
        presentation.status = state.sections.isEmpty ? nil : state.status
        updateHeader()
        tableView.isScrollEnabled = !state.sections.isEmpty
        addWalletItem?.isEnabled = state.store.isStoreReady && view.isUserInteractionEnabled
        updateWalletActions(in: state.store)
        for section in Set(tableView.indexPathsForVisibleRows?.map(\.section) ?? []) {
            (tableView.headerView(forSection: section) as? AccountsHeaderView)?.setEditButtonEnabled(state.store.isAvailable)
        }
    }

    private func updateHeader() {
        tableView.installWalletTitle(Strings.wallets, status: presentation.status,
                                     showsNameFailure: presentation.showsNameFailure) { [weak self] in
            self?.retryWalletLoad()
        }
    }

    private func setNameFailureVisible(_ visible: Bool) {
        guard presentation.showsNameFailure != visible else { return }
        presentation.showsNameFailure = visible
        updateHeader()
    }

    private func revealHeaderStatus() {
        tableView.layoutIfNeeded()
        guard let header = tableView.tableHeaderView else { return }
        let bottom = CGRect(x: 0, y: max(header.frame.maxY - 1, 0), width: 1, height: 1)
        tableView.scrollRectToVisible(bottom, animated: false)
        if header.frame.height <= tableView.bounds.height { tableView.setContentOffset(.zero, animated: false) }
    }

    private func authenticateForStoreAction(
        in scene: UIWindowScene, reason: String, passwordReason: String?,
        challenge: WalletAuthenticationChallenge, isAvailable: () -> Bool
    ) async -> WalletAuthenticationGrant? {
        guard let authorization = await authenticate(self, reason, passwordReason, challenge) else {
            challenge.invalidate()
            return nil
        }
        if !Task.isCancelled, sceneActivationState(scene) == .foregroundInactive {
            let activations = sceneNotifications.notifications(named: UIScene.didActivateNotification, object: scene).map { _ in () }
            for await _ in activations {
                if Task.isCancelled || sceneActivationState(scene) != .foregroundInactive { break }
            }
        }
        guard !Task.isCancelled, canPresent(in: scene), isAvailable() else {
            authorization.invalidate()
            return nil
        }
        return authorization
    }

    func retryWalletLoad() {
        guard presentation.canRetryLoad, canStartWalletAction else { return }
        model.retry()
    }

    private func beginStoreAction() -> Bool {
        canStartWalletAction && walletsManager.isStoreReady && beginWalletAction()
    }

    private func trackWalletActions(for wallet: WalletSnapshot, in snapshot: WalletListSnapshot,
                                    sheet: UIAlertController? = nil, account: WalletAccount? = nil,
                                    store: [UIAlertAction] = [], names: [UIAlertAction] = [], exports: [UIAlertAction]) {
        walletActionSheet = sheet
        walletActions = (wallet, account, store, names, exports)
        updateWalletActions(in: snapshot)
    }

    private func actions(for wallet: WalletSnapshot, account: WalletAccount? = nil,
                         in store: WalletListSnapshot) -> WalletListModel.Actions {
        model.actions(for: wallet, account: account, in: store,
                      interaction: canStartWalletAction ? .enabled : .disabled, savingName: edits.isSavingName)
    }

    private func updateWalletActions(in store: WalletListSnapshot) {
        guard let walletActions else { return }
        let actions = actions(for: walletActions.wallet, account: walletActions.account, in: store)
        for action in walletActions.store { action.isEnabled = actions.canEdit }
        for action in walletActions.names { action.isEnabled = actions.canRename }
        for action in walletActions.exports { action.isEnabled = actions.canExport }
        if let sheet = walletActionSheet, sheet.message != actions.message(for: walletActions.account) {
            sheet.dismissAfterCurrentTransition(animated: false)
        }
    }

    private func reloadData() {
        let offset = tableView.contentOffset
        let wasShowingRetry = presentation.status?.showsRetry == true
        let state = model.presentation()
        displayed = state
        tableView.reloadData()
        updateDataState(state)
        if !wasShowingRetry, presentation.status?.showsRetry == true {
            revealHeaderStatus()
        } else {
            tableView.setContentOffset(offset, animated: false)
        }
    }

    @objc private func preferencesButtonTapped() {
        guard canStartWalletAction, presentedViewController == nil, beginWalletAction() else { return }
        let actionSheet = UIAlertController(title: Strings.bigWallet, message: nil, preferredStyle: .actionSheet)
        actionSheet.popoverPresentationController?.barButtonItem = preferencesItem

        let appStoreAction = UIAlertAction(title: Strings.rateOnTheAppStore, style: .default) { [weak self] _ in
            guard self?.beginWalletAction() == true else { return }
            ReviewRequster.didClickAppStoreReviewButton()
        }

        let xAction = UIAlertAction(title: Strings.viewOnX, style: .default) { [weak self] _ in
            guard self?.beginWalletAction() == true else { return }
            UIApplication.shared.open(URL.x)
        }
        let githubAction = UIAlertAction(title: Strings.viewOnGithub, style: .default) { [weak self] _ in
            guard self?.beginWalletAction() == true else { return }
            UIApplication.shared.open(URL.github)
        }
        let emailAction = UIAlertAction(title: Strings.dropUsALine, style: .default) { [weak self] _ in
            guard self?.beginWalletAction() == true else { return }
            UIApplication.shared.open(URL.email)
        }
        let howToEnableSafariExtension = UIAlertAction(title: Strings.enableSafariExtension, style: .default) { [weak self] _ in
            guard self?.beginWalletAction() == true else { return }
            UIApplication.shared.open(URL.iosSafariGuide)
        }
        let repairNetworks = UIAlertAction(title: Strings.repairCustomNetworks.withEllipsis, style: .default) { [weak self, weak actionSheet] _ in
            self?.repairCustomNetworks(dismissing: actionSheet)
        }
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        actionSheet.addAction(howToEnableSafariExtension)
        actionSheet.addAction(repairNetworks)
        actionSheet.addAction(appStoreAction)

        actionSheet.addAction(githubAction)
        actionSheet.addAction(emailAction)
        actionSheet.addAction(xAction)
        actionSheet.addAction(cancelAction)
        present(actionSheet, animated: true)
    }

    func repairCustomNetworks(dismissing preferences: UIAlertController? = nil) {
        guard !customNetworkRecovery.isActive, !isMutatingWallet, !walletCreation.isActive,
              presentedViewController == nil || presentedViewController === preferences,
              beginWalletAction(), canPresent(in: nil), let scene = viewIfLoaded?.window?.windowScene else { return }
        customNetworkRecovery.start(
            access: access, prepare: services.prepareRecovery, recover: services.recover,
            dismissPreferences: { [weak preferences] in
                if let preferences {
                    await withCheckedContinuation { continuation in
                        preferences.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
                    }
                }
            },
            canPresent: { [weak self, weak scene, access] in
                guard let self, let scene, self.access === access else { return false }
                return canPresent(in: scene) && presentedViewController == nil
            }
        ) { [weak self] event in
            guard let self else { return }
            switch event {
            case .confirm(let id):
                presentCustomNetworkConfirmation(id: id)
            case .finished(let outcome):
                if let outcome { showMessageAlert(text: outcome.title, message: outcome.message) }
                updateWalletMutationPresentation()
            }
        }
        cancelAuthenticationAndSecretPresentation()
        updateWalletMutationPresentation()
    }

    private func presentCustomNetworkConfirmation(id: UUID) {
        let alert = UIAlertController(title: Strings.resetCustomNetworks,
                                      message: Strings.customNetworkRecoveryExplanation, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel) { [weak self] _ in
            self?.completeCustomNetworkRecoveryConfirmation(false, id: id)
        })
        alert.addAction(UIAlertAction(title: Strings.reset, style: .destructive) { [weak self] _ in
            self?.completeCustomNetworkRecoveryConfirmation(true, id: id)
        })
        customNetworkRecoveryAlert = alert
        present(alert, animated: true)
    }

    func completeCustomNetworkRecoveryConfirmation(_ confirmed: Bool, id: UUID? = nil) {
        guard let current = customNetworkRecovery.confirmationID, id == nil || id == current else { return }
        guard let alert = customNetworkRecoveryAlert else {
            customNetworkRecovery.respond(false, id: current)
            return
        }
        let accepted = confirmed && beginWalletAction()
        customNetworkRecoveryAlert = nil
        customNetworkRecovery.respond(accepted, id: current) {
            await withCheckedContinuation { continuation in
                alert.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
            }
        }
    }

    private func cancelCustomNetworkRecovery() {
        customNetworkRecovery.cancel()
        customNetworkRecoveryAlert?.dismissAfterCurrentTransition(animated: true)
        customNetworkRecoveryAlert = nil
        updateWalletMutationPresentation()
    }

    @objc private func addWallet() {
        guard presentedViewController == nil, beginStoreAction() else { return }
        let actionSheet = UIAlertController(title: Strings.addWallet, message: nil, preferredStyle: .actionSheet)
        actionSheet.popoverPresentationController?.barButtonItem = addWalletItem
        let newAccountAction = UIAlertAction(title: Strings.createNew, style: .default) { [weak self] _ in
            self?.createNewWallet()
        }
        let importAccountAction = UIAlertAction(title: Strings.importExisting, style: .default) { [weak self] _ in
            self?.importExistingWallet()
        }
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        actionSheet.addAction(newAccountAction)
        actionSheet.addAction(importAccountAction)
        actionSheet.addAction(cancelAction)
        present(actionSheet, animated: true)
    }

    private func createNewWallet() {
        guard beginStoreAction() else { return }
        let alert = UIAlertController(title: Strings.backUpNewWallet, message: Strings.youWillSeeSecretWords, preferredStyle: .alert)
        let okAction = UIAlertAction(title: Strings.ok, style: .default) { [weak self] _ in
            self?.createNewWalletAndShowSecretWords()
        }
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        alert.addAction(cancelAction)
        alert.addAction(okAction)
        present(alert, animated: true)
    }

    func createNewWalletAndShowSecretWords() {
        guard beginStoreAction(), let id = walletCreation.beginConfirmation() else { return }
        guard let token = beginSecretPresentation(onEnd: { [weak walletCreation] in
            walletCreation?.backupEnded(id)
        }) else {
            walletCreation.cancel()
            updateWalletMutationPresentation()
            return
        }
        walletCreation.confirm(id, store: walletsManager, access: access) { [weak self] event in
            guard let self else { return }
            switch event {
            case .saved:
                reloadData()
            case .reveal(let wallet, let authorization):
                guard secretPresentation.validate(token) else {
                    authorization?.invalidate()
                    secretPresentation.invalidate(ifCurrent: token)
                    return
                }
                guard let authorization else {
                    secretPresentation.finish(token, copying: false)
                    showBackupFailure(initial: true)
                    return
                }
                showKey(.init(wallet: wallet), authorization: authorization, initialBackupToken: token)
            case .failed, .finished:
                secretPresentation.invalidate(ifCurrent: token)
                updateWalletMutationPresentation()
                if case .failed = event, canPresent(in: nil) { showMessageAlert(text: Strings.somethingWentWrong) }
            }
        }
    }

    func showKey(_ backup: WalletBackupRequest, authorization: WalletAuthenticationGrant,
                 initialBackupToken: SecretAlertPresentation.Token? = nil) {
        let wallet = backup.wallet
        guard !customNetworkRecovery.isActive, validateCurrentAccess(), walletsManager.canExport(wallet),
              let token = initialBackupToken ?? beginSecretPresentation() else {
            authorization.invalidate()
            if let initialBackupToken { secretPresentation.invalidate(ifCurrent: initialBackupToken) }
            return
        }
        guard secretPresentation.validate(token) else {
            authorization.invalidate()
            secretPresentation.invalidate(ifCurrent: token)
            return
        }
        keyExportTask?.cancel()
        keyExportTask = Task { [weak self, walletsManager] in
            guard let self else { authorization.invalidate(); return }
            guard !Task.isCancelled, validateCurrentAccess() else {
                authorization.invalidate()
                secretPresentation.invalidate(ifCurrent: token)
                return
            }
            let secret: WalletExportedSecret
            do {
                secret = try await backup.export(using: walletsManager, authorization: authorization)
            } catch {
                let shouldReport = !Task.isCancelled && !(error is CancellationError) && secretPresentation.validate(token) && walletsManager.canExport(wallet)
                secretPresentation.finish(token, copying: false)
                guard shouldReport else { return }
                if initialBackupToken != nil {
                    showBackupFailure(initial: true)
                } else {
                    reportBackupReadFailure(error)
                }
                return
            }
            guard !Task.isCancelled, validateCurrentAccess(), secretPresentation.validate(token) else {
                secret.invalidate()
                secretPresentation.invalidate(ifCurrent: token)
                return
            }
            secretPresentation.show(secret, title: backup.title, token: token,
                onFailure: { [weak self] copying in
                    guard let self, walletsManager.canExport(wallet) else { return }
                    if copying { showMessageAlert(text: Strings.copyFailed) }
                    else { showBackupFailure(initial: initialBackupToken != nil) }
                }, from: self)
        }
    }

    private func beginBackup() -> UUID {
        let id = UUID()
        backupID = id
        updateWalletMutationPresentation()
        return id
    }

    private func finishBackup(_ id: UUID) {
        guard backupID == id else { return }
        backupID = nil
        updateWalletMutationPresentation()
    }

    func beginSecretPresentation(onEnd: (() -> Void)? = nil) -> SecretAlertPresentation.Token? {
        guard !customNetworkRecovery.isActive else { return nil }
        keyExportTask?.cancel()
        keyExportTask = nil
        secretScene = viewIfLoaded?.window?.windowScene
        let id = beginBackup()
        guard let token = secretPresentation.begin(onEnd: { [weak self] in
            self?.finishBackup(id)
            onEnd?()
        }) else {
            finishBackup(id)
            return nil
        }
        return token
    }

    private func invalidateSecretPresentation() {
        secretPresentation.invalidate()
        keyExportTask?.cancel()
        keyExportTask = nil
    }

    private func cancelAuthenticationAndSecretPresentation() {
        cancelRemoval()
        let id = backupID
        authenticationTask?.cancel()
        authenticationTask = nil
        invalidateSecretPresentation()
        if let id { finishBackup(id) }
    }

    @objc private func secretSceneDeactivated(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              scene === secretScene || scene === viewIfLoaded?.window?.windowScene else { return }
        invalidateSecretPresentation()
    }

    @objc private func secretSceneExited(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              scene === secretScene || scene === viewIfLoaded?.window?.windowScene else { return }
        cancelAuthenticationAndSecretPresentation()
    }

    @objc private func secretProtectedDataUnavailable() {
        cancelAuthenticationAndSecretPresentation()
    }

    private func importExistingWallet() {
        guard beginStoreAction() else { return }
        let importViewController = ImportViewController(access: walletAccess, store: walletsManager)
        present(importViewController.inNavigationController, animated: true)
    }

    private func showActionsForWallet(wallet: WalletSnapshot, headerView: AccountsHeaderView) {
        guard canStartWalletAction, presentedViewController == nil, beginWalletAction() else { return }
        let store = walletsManager.listSnapshot
        if store.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet); return }
        let actions = actions(for: wallet, in: store)
        let currentName = services.names.wallet(wallet)

        let actionSheet = UIAlertController(title: currentName ?? Strings.multicoinWallet,
                                            message: actions.verificationMessage, preferredStyle: .actionSheet)
        actionSheet.popoverPresentationController?.sourceView = headerView
        actionSheet.popoverPresentationController?.sourceRect = headerView.bounds

        let editAction = UIAlertAction(title: Strings.editAccounts, style: .default) { [weak self] _ in
            guard let self, beginStoreAction(), let current = walletsManager.currentWallet(id: wallet.id),
                  current.hasSameAccountSource(as: wallet), walletsManager.canEdit(current) else { return }
            let editAccountsViewController = EditAccountsViewController(wallet: current, services: services, access: walletAccess)
            present(editAccountsViewController.inNavigationController, animated: true)
        }

        let nameActionTitle = currentName == nil ? Strings.setName : Strings.editName
        let nameAction = UIAlertAction(title: nameActionTitle, style: .default) { [weak self] _ in
            self?.editName(for: wallet)
        }

        let showKeyAction = UIAlertAction(title: actions.backupTitle, style: .default) { [weak self] _ in
            self?.didTapExportWallet(.init(wallet: wallet))
        }

        let removeAction = UIAlertAction(title: Strings.removeWallet, style: .destructive) { [weak self] _ in
            self?.beginRemoval(wallet: wallet)
        }

        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)

        trackWalletActions(for: wallet, in: store, sheet: actionSheet, store: [editAction, removeAction], names: [nameAction], exports: [showKeyAction])
        actionSheet.addAction(editAction)
        actionSheet.addAction(nameAction)
        actionSheet.addAction(showKeyAction)
        actionSheet.addAction(removeAction)
        actionSheet.addAction(cancelAction)
        present(actionSheet, animated: true)
    }

    private func editName(for wallet: WalletSnapshot, account: WalletAccount? = nil) {
        guard canStartWalletAction, !edits.isSavingName, walletsManager.canRename(wallet, account: account), beginWalletAction(), viewIfLoaded?.window != nil else { return }
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        let initialName = services.names.name(for: wallet, account: account)
        let alert = UIAlertController(title: initialName == nil ? Strings.setName : Strings.editName,
                                      message: nil, preferredStyle: .alert)
        alert.addTextField {
            $0.text = initialName
            $0.placeholder = account?.croppedAddress ?? Strings.multicoinWallet
        }
        alert.addAction(UIAlertAction(title: Strings.ok, style: .default) { [weak self, weak alert] _ in
            guard let self, let alert else { return }
            let name = alert.textFields?.first?.text ?? ""
            confirmRename(wallet, account: account, from: initialName, to: name) { [services] session in
                try await services.rename(wallet, account, name, session)
            }
        })
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel) { [weak self] _ in
            _ = self?.beginWalletAction()
        })
        present(alert, animated: true)
        alert.textFields?.first?.becomeFirstResponder()
    }

    func confirmRename(_ wallet: WalletSnapshot, account: WalletAccount? = nil, from initialName: String?, to name: String,
                       rename: @escaping @MainActor (WalletAccessSession) async throws -> Void) {
        guard !edits.isSavingName, beginWalletAction(), name != (initialName ?? ""), canPresent(in: nil),
              let scene = viewIfLoaded?.window?.windowScene, let session = access.session else { return }
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        edits.start(.rename, access: walletAccess, operation: { [weak scene, walletsManager] current in
            guard scene != nil, current === session else { throw CancellationError() }
            guard walletsManager.canRename(wallet, account: account) else { throw WalletsManager.Error.accountSourceChanged }
            try await rename(current)
        }, finish: { [weak self, weak scene] failure in
            guard let self else { return }
            if failure != nil { recordNameSaveFailure(in: scene) }
            updateWalletActions(in: walletsManager.listSnapshot)
        })
        updateWalletActions(in: walletsManager.listSnapshot)
    }

    private func recordNameSaveFailure(in scene: UIWindowScene?) {
        guard !Task.isCancelled, let scene, hasCurrentWalletPresentation else { return }
        pendingNameSaveFailureScene = scene
        showPendingNameSaveFailure()
    }

    private func showPendingNameSaveFailure() {
        guard let scene = pendingNameSaveFailureScene, canPresent(in: scene) else { return }
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(true)
        revealHeaderStatus()
        UIAccessibility.post(notification: .announcement, argument: Strings.failedToSaveName)
    }

    private func beginPublicAccountAction(_ account: WalletAccount, wallet: WalletSnapshot) -> Bool {
        guard canStartWalletAction, walletsManager.canUsePublicAccount(account, wallet: wallet) else { return false }
        return beginWalletAction()
    }

    func copyAddress(_ account: WalletAccount, wallet: WalletSnapshot) {
        guard beginPublicAccountAction(account, wallet: wallet) else { return }
        UIPasteboard.general.string = account.address
    }

    private func showUnlockRecovery(for wallet: WalletSnapshot) {
        if walletsManager.offersWalletRecovery {
            didTapExportWallet(.init(wallet: wallet))
            return
        }
        let alert = UIAlertController(title: Strings.failedToLoad, message: Strings.walletUnlockRecovery, preferredStyle: .alert)
        if walletsManager.isStoreReady {
            alert.addAction(UIAlertAction(title: Strings.importWallet, style: .default) { [weak self] _ in
                self?.importExistingWallet()
            })
        }
        alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel))
        present(alert, animated: true)
    }

    private func showActionsForAccount(_ account: WalletAccount, wallet: WalletSnapshot, cell: UITableViewCell?) {
        guard canStartWalletAction, presentedViewController == nil, beginWalletAction() else { return }
        let store = walletsManager.listSnapshot
        let actions = actions(for: wallet, account: account, in: store)
        if !actions.canUseAddress && !actions.canExport {
            if store.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet) }
            return
        }
        let message = actions.message(for: account)
        let actionSheet = UIAlertController(title: account.coin.name, message: message, preferredStyle: .actionSheet)
        let anchor: UIView = cell ?? tableView
        actionSheet.popoverPresentationController?.sourceView = anchor
        actionSheet.popoverPresentationController?.sourceRect = anchor.bounds

        let showKeyAction = UIAlertAction(title: actions.backupTitle, style: .default) { [weak self] _ in
            self?.didTapExportWallet(.init(wallet: wallet))
        }

        let removeAction = UIAlertAction(title: actions.removalTitle, style: .destructive) { [weak self] _ in
            self?.beginRemoval(wallet: wallet, account: account)
        }

        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)

        if actions.canUseAddress {
            for (name, url) in account.coin.explorersFor(address: account.address) {
                let explorerAction = UIAlertAction(title: name, style: .default) { [weak self] _ in
                    guard self?.beginPublicAccountAction(account, wallet: wallet) == true else { return }
                    UIApplication.shared.open(url)
                }
                actionSheet.addAction(explorerAction)
            }
            actionSheet.addAction(UIAlertAction(title: Strings.copyAddress, style: .default) { [weak self] _ in
                self?.copyAddress(account, wallet: wallet)
            })
        }

        let currentName = services.names.account(wallet.id, account)
        let nameActionTitle = currentName == nil ? Strings.setName : Strings.editName
        let nameAction = UIAlertAction(title: nameActionTitle, style: .default) { [weak self] _ in
            self?.editName(for: wallet, account: account)
        }
        actionSheet.addAction(nameAction)

        actionSheet.addAction(showKeyAction)
        var exports = [showKeyAction]
        if wallet.isMnemonic {
            let showPrivateKeyAction = UIAlertAction(title: Strings.showPrivateKey, style: .default) { [weak self] _ in
                self?.didTapExportWallet(.init(wallet: wallet, account: account))
            }
            actionSheet.addAction(showPrivateKeyAction)
            exports.append(showPrivateKeyAction)
        }
        trackWalletActions(for: wallet, in: store, sheet: actionSheet, account: account, store: [removeAction], names: [nameAction], exports: exports)
        actionSheet.addAction(removeAction)
        actionSheet.addAction(cancelAction)
        present(actionSheet, animated: true)
    }

    private func beginRemoval(wallet: WalletSnapshot, account: WalletAccount? = nil) {
        guard beginStoreAction(), walletsManager.canEdit(wallet) else { return }
        switch removal.begin(wallet: wallet, account: account) {
        case .perform(let edit):
            performWalletRemoval(edit)
        case .confirm(let confirmation):
            let alert = UIAlertController(title: confirmation.title, message: confirmation.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: Strings.cancel, style: .cancel) { [weak self] _ in
                guard let self, removal.isConfirming(confirmation) else { return }
                removalWarning = nil
                removal.dismiss(confirmation)
            })
            alert.addAction(UIAlertAction(title: Strings.removeAnyway, style: .destructive) { [weak self] _ in
                self?.authenticateForRemoval(confirmation)
            })
            removalWarning = alert
            present(alert, animated: true)
        }
    }

    private func cancelRemoval() {
        let warning = removalWarning
        removalWarning = nil
        removal.cancel()
        warning?.dismissAfterCurrentTransition(animated: false)
    }

    func authenticateForRemoval(_ confirmation: WalletRemovalState.Confirmation) {
        guard removal.isConfirming(confirmation) else { return }
        removalWarning = nil
        guard beginStoreAction(), let scene = viewIfLoaded?.window?.windowScene else {
            removal.dismiss(confirmation)
            return
        }
        authenticationTask?.cancel()
        removal.confirm(confirmation, credentials: access.credentials, validate: { [weak self, weak scene] in
            guard let self, let scene else { return false }
            return viewIfLoaded?.window?.windowScene === scene && canStartWalletAction && validateCurrentAccess()
        }, authenticate: { [weak self, weak scene] challenge in
            guard let self, let scene else { return nil }
            return await authenticateForStoreAction(
                in: scene, reason: Strings.removeWallet, passwordReason: Strings.toRemoveWallet, challenge: challenge,
                isAvailable: { walletsManager.isStoreReady })
        }, perform: { [weak self] edit in
            guard let self, beginStoreAction() else { return }
            performWalletRemoval(edit)
        })
    }

    private func performWalletRemoval(_ edit: WalletRemovalState.Edit) {
        guard validateCurrentAccess(), walletsManager.isStoreReady, canStartWalletAction else { return }
        edits.start(.removal(edit.scope), access: walletAccess, operation: { [walletsManager] session in
            try await edit.apply(to: walletsManager, access: session)
        }, finish: { [weak self] failure in
            guard let self else { return }
            updateWalletMutationPresentation()
            if let failure { showMessageAlert(text: failure) }
            else { reloadData() }
        })
        updateWalletMutationPresentation()
    }

    private func showBackupFailure(initial: Bool = false) {
        let message = initial ? String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords) : nil
        showMessageAlert(text: Strings.walletBackupFailed, message: message)
    }

    private func reportBackupReadFailure(_ error: Error) {
        if isUnreadableWalletBackup(error) { showBackupFailure() }
    }

    private func updateWalletMutationPresentation() {
        guard isViewLoaded else { return }
        let enabled = canStartWalletAction && hasCurrentWalletPresentation
        view.isUserInteractionEnabled = enabled
        addWalletItem?.isEnabled = enabled && walletsManager.isStoreReady
        preferencesItem?.isEnabled = enabled
    }


    func didTapExportWallet(_ backup: WalletBackupRequest) {
        let wallet = backup.wallet
        let store = walletsManager.listSnapshot
        guard canStartWalletAction, store.canExport(wallet), beginWalletAction() else { return }
        let message = backup.account.map { services.names.label(for: $0, walletID: wallet.id) }
        let alert = UIAlertController(title: backup.warning, message: message, preferredStyle: .alert)
        let okAction = UIAlertAction(title: Strings.iUnderstandTheRisks, style: .default) { [weak self, weak alert] _ in
            self?.authenticateForExport(backup, dismissing: alert)
        }
        trackWalletActions(for: wallet, in: store, exports: [okAction])
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        alert.addAction(cancelAction)
        alert.addAction(okAction)
        present(alert, animated: true)
    }

    func authenticateForExport(_ backup: WalletBackupRequest, dismissing warning: UIAlertController? = nil) {
        let wallet = backup.wallet
        guard canStartWalletAction, walletsManager.canExport(wallet), beginWalletAction(), let confirmedSession = access.session,
              let scene = viewIfLoaded?.window?.windowScene else { return }
        cancelRemoval()
        authenticationTask?.cancel()
        let id = beginBackup()
        authenticationTask = Task { [weak self, weak scene, walletsManager] in
            defer { self?.finishBackup(id) }
            if let warning {
                await withCheckedContinuation { continuation in
                    warning.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
                }
            }
            guard let self, let scene, !Task.isCancelled, backupID == id, access.session === confirmedSession, canPresent(in: scene),
                  walletsManager.canExport(wallet), presentedViewController == nil else { return }
            let challenge: WalletAuthenticationChallenge
            do {
                challenge = try await backup.makeChallenge(using: walletsManager)
            } catch {
                if !Task.isCancelled, viewIfLoaded?.window?.windowScene === scene,
                   walletsManager.canExport(wallet), validateSecretPresentation() {
                    reportBackupReadFailure(error)
                }
                return
            }
            guard !Task.isCancelled, backupID == id, canPresent(in: scene), presentedViewController == nil,
                  walletsManager.canExport(wallet) else { challenge.invalidate(); return }
            let authorization = await authenticateForStoreAction(
                in: scene, reason: backup.reason.title, passwordReason: backup.passwordReason, challenge: challenge,
                isAvailable: { walletsManager.canExport(wallet) })
            guard let authorization, !Task.isCancelled, backupID == id, presentedViewController == nil, validateCurrentAccess(),
                  viewIfLoaded?.window?.windowScene === scene, validateSecretPresentation() else {
                authorization?.invalidate()
                return
            }
            showKey(backup, authorization: authorization)
        }
    }

}

extension AccountsListViewController: UITableViewDelegate, UITableViewDataSource {
    func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].entries.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = sections[indexPath.section].entries[indexPath.row]
        let title = services.names.label(for: item.account, walletID: item.wallet.id)
        let needsRecovery = displayed?.store.isWalletUnreadable(item.wallet) == true ||
            displayed?.store.exceedsAutomaticVerificationLimit(item.wallet) == true
        let cell = self.tableView.accountCell(at: indexPath, separatorInset: 58) { cell in
            WalletAccountRow(title: needsRecovery ? "⚠️ " + title : title, coinName: item.account.coin.name,
                             image: item.account.image) { [weak self, weak cell] in
                guard let self, let cell, let index = self.tableView.indexPath(for: cell),
                      let entry = entry(at: index), entry.represents(item) else { return }
                showActionsForAccount(entry.account, wallet: entry.wallet, cell: cell)
            }
        }
#if os(visionOS)
        cell.backgroundColor = .secondarySystemGroupedBackground
#endif
        return cell
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let header = self.tableView.walletHeader() else { return nil }
        if let wallet = sections[section].mnemonicWallet {
            let title = services.names.wallet(wallet) ?? Strings.multicoinWallet
            header.configure(title: title, enabled: displayed?.store.isAvailable == true) { [weak self, weak header] in
                guard let self, let header, walletsManager.canExportWallets, sections.indices.contains(section),
                      self.tableView.headerView(forSection: section) === header, let current = sections[section].mnemonicWallet, current.hasSameAccountSource(as: wallet) else { return }
                showActionsForWallet(wallet: current, headerView: header)
            }
        } else {
            header.configure(title: Strings.privateKeyWallets, enabled: false, edit: nil)
        }
        return header
    }

    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        guard hasCurrentWalletPresentation, walletsManager.isStoreReady, let item = entry(at: indexPath) else { return false }
        return walletsManager.canEdit(item.wallet)
    }

    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, beginStoreAction(), let item = entry(at: indexPath),
              walletsManager.canEdit(item.wallet) else { return }
        beginRemoval(wallet: item.wallet, account: item.account)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let item = entry(at: indexPath) else { return }
        showActionsForAccount(item.account, wallet: item.wallet, cell: tableView.cellForRow(at: indexPath))
    }

    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat { 15 }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        max(42, UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: tableView.traitCollection).lineHeight + 16)
    }
}

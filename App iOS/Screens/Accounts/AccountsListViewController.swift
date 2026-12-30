import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import SwiftUI
import UIKit

final class AccountsListViewController: WalletAccessViewController {
    private var sections = [WalletAccountSection]()
    let presentation = AccountsListPresentation()
    let tableView = WalletActivityTableView()
    var walletsManager = ApplicationServices.shared.wallets
    var sceneNotifications = NotificationCenter.default
    var sceneActivationState: @MainActor (UIWindowScene) -> UIScene.ActivationState = { $0.activationState }
    var authenticate: @MainActor (UIViewController, String, String?, WalletAuthenticationChallenge) async -> WalletAuthenticationGrant? = {
        controller, reason, passwordReason, challenge in
        await LocalAuthentication.authorize(reason: reason, presentPasswordAlertFrom: { controller },
            passwordReason: passwordReason, challenge: challenge, credentials: ApplicationServices.shared.credentials)
    }
    var prepareCustomNetworkRecovery: @MainActor (WalletAccessSession) async throws -> CustomNetworkRecovery? = {
        try await ApplicationServices.shared.prepareCustomNetworkRecovery(access: $0)
    }
    var recoverCustomNetworks: @MainActor (CustomNetworkRecovery, WalletAccessSession) async throws -> Void = {
        try await ApplicationServices.shared.recoverCustomNetworks($0, access: $1)
    }
    private let customNetworkRecovery = CustomNetworkRecoveryState()
    private weak var customNetworkRecoveryAlert: UIAlertController?
    private var loadTask: Task<Void, Never>?
    private var authenticationTask: Task<Void, Never>?
    private var keyExportTask: Task<Void, Never>?
    let removal = WalletRemovalState()
    private weak var removalWarning: UIAlertController?
    private var walletMutationTask: Task<Void, Never>? {
        didSet { updateWalletMutationPresentation() }
    }
    private var isMutatingWallet: Bool { walletMutationTask != nil }
    private let walletCreation = WalletCreationState()
    private var backupID: UUID?
    private var canStartWalletAction: Bool {
        !isMutatingWallet && !walletCreation.isActive && backupID == nil && !customNetworkRecovery.isActive
    }
    private var nameSaveTask: Task<Void, Never>?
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

    private var wallets = [WalletSnapshot]()

    private var preferencesItem: UIBarButtonItem?
    private var addWalletItem: UIBarButtonItem?

    isolated deinit {
        keyExportTask?.cancel()
        loadTask?.cancel()
        authenticationTask?.cancel()
        walletMutationTask?.cancel()
        nameSaveTask?.cancel()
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
            nameSaveTask?.cancel()
            pendingNameSaveFailureScene = nil
        }
        if leaving || view.window == nil {
            loadTask?.cancel()
            loadTask = nil
            walletCreation.cancel()
            cancelAuthenticationAndSecretPresentation()
            walletMutationTask?.cancel()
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
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged(_:)), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged(_:)), name: .walletDisplayNamesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletLoadStateChanged), name: .walletsLoadStateChanged, object: walletsManager)
        startLoadingIfNeeded()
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
        updateDataState()
        startLoadingIfNeeded()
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
        walletMutationTask?.cancel()
        walletMutationTask = nil
        nameSaveTask?.cancel()
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        loadTask?.cancel()
        loadTask = nil
    }

    private func entry(at indexPath: IndexPath) -> WalletAccountSection.Entry? {
        guard sections.indices.contains(indexPath.section) else { return nil }
        let entries = sections[indexPath.section].entries
        return entries.indices.contains(indexPath.row) ? entries[indexPath.row] : nil
    }

    @objc private func walletsChanged(_ notification: Notification) {
        guard validateCurrentAccess() else { return }
        if notification.name == .walletsChanged { secretPresentation.sourceDidChange() }
        reloadData()
    }

    private func updateDataState() {
        let failed: Bool
        switch walletsManager.loadState {
        case .failed: failed = true
        case .idle, .loading, .ready: failed = false
        }
        let ready = walletsManager.isStoreReady
        if ready {
            presentation.state = sections.isEmpty ? .noData : .hasData
        } else if sections.isEmpty {
            presentation.state = failed ? .failedToLoad : .loading
        } else {
            presentation.state = .hasData
        }
        let hasUnreadableWallets = ready && wallets.contains(where: walletsManager.isWalletUnreadable)
        let needsCheck = ready && wallets.contains(where: walletsManager.needsWalletCheck)
        let canRetry = failed || hasUnreadableWallets || needsCheck
        let exceedsLimit = ready && !canRetry && wallets.contains(where: walletsManager.exceedsAutomaticVerificationLimit)
        presentation.canRetryLoad = canRetry && loadTask == nil
        let showStatus = !sections.isEmpty && (!ready || canRetry || exceedsLimit)
        if showStatus {
            let message: String
            if hasUnreadableWallets {
                message = Strings.walletUnlockRecovery
            } else if walletsManager.offersWalletRecovery {
                message = Strings.walletRecoveryAvailable
            } else if exceedsLimit {
                message = wallets.count == 1 ? verificationLimitMessage(for: wallets[0]) ?? Strings.walletVerificationLimitSummary
                                              : Strings.walletVerificationLimitSummary
            } else {
                message = failed || needsCheck ? Strings.failedToLoad : Strings.loading
            }
            presentation.status = WalletListStatus(message: message, showsRetry: canRetry,
                                                   canRetry: presentation.canRetryLoad,
                                                   showsProgress: (!ready && !failed) || loadTask != nil)
        } else {
            presentation.status = nil
        }
        updateHeader()
        tableView.isScrollEnabled = !sections.isEmpty
        addWalletItem?.isEnabled = ready && view.isUserInteractionEnabled
        updateWalletActions()
        for section in Set(tableView.indexPathsForVisibleRows?.map(\.section) ?? []) {
            (tableView.headerView(forSection: section) as? AccountsHeaderView)?.setEditButtonEnabled(walletsManager.canExportWallets)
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

    @objc private func walletLoadStateChanged() {
        guard validateCurrentAccess() else { return }
        if !walletsManager.isStoreReady && !secretPresentation.isFinishingFailedValidation {
            cancelAuthenticationAndSecretPresentation()
        }
        reloadData()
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

    private func startLoadingIfNeeded() {
        switch walletsManager.loadState {
        case .idle, .loading: loadWallets(retry: false)
        case .ready, .failed: break
        }
    }

    func retryWalletLoad() {
        guard presentation.canRetryLoad, beginWalletAction() else { return }
        loadWallets(retry: true)
    }

    private func loadWallets(retry: Bool) {
        guard validateCurrentAccess(), loadTask == nil else { return }
        loadTask = Task { [weak self, walletsManager] in
            if retry { await walletsManager.retryWalletLoad() }
            else { await walletsManager.start() }
            guard let self, !Task.isCancelled, validateCurrentAccess() else { return }
            loadTask = nil
            updateDataState()
        }
        updateDataState()
    }

    private func beginStoreAction() -> Bool {
        canStartWalletAction && walletsManager.isStoreReady && beginWalletAction()
    }

    private func trackWalletActions(for wallet: WalletSnapshot, sheet: UIAlertController? = nil, account: WalletAccount? = nil,
                                    store: [UIAlertAction] = [], names: [UIAlertAction] = [], exports: [UIAlertAction]) {
        walletActionSheet = sheet
        walletActions = (wallet, account, store, names, exports)
        updateWalletActions()
    }

    private func updateWalletActions() {
        guard let walletActions else { return }
        let canEdit = walletsManager.canEdit(walletActions.wallet)
        let canExport = walletsManager.canExport(walletActions.wallet)
        for action in walletActions.store { action.isEnabled = canEdit }
        for action in walletActions.names { action.isEnabled = nameSaveTask == nil && walletsManager.canRename(walletActions.wallet, account: walletActions.account) }
        for action in walletActions.exports { action.isEnabled = canExport }
        if let sheet = walletActionSheet {
            let address = walletActions.account.flatMap { account in
                walletsManager.canUsePublicAccount(account, wallet: walletActions.wallet) ? account.address : nil
            }
            let message = address ?? verificationLimitMessage(for: walletActions.wallet)
            if sheet.message != message { sheet.dismissAfterCurrentTransition(animated: false) }
        }
    }

    private func reloadData() {
        let offset = tableView.contentOffset
        let wasShowingRetry = presentation.status?.showsRetry == true
        wallets = walletsManager.walletsForDisplay
        sections = WalletAccountSection.sections(for: wallets)
        tableView.reloadData()
        updateDataState()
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
            access: access, prepare: prepareCustomNetworkRecovery, recover: recoverCustomNetworks,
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
                showKey(wallet: wallet, specificAccount: nil, authorization: authorization, initialBackupToken: token)
            case .failed, .finished:
                secretPresentation.invalidate(ifCurrent: token)
                updateWalletMutationPresentation()
                if case .failed = event, canPresent(in: nil) { showMessageAlert(text: Strings.somethingWentWrong) }
            }
        }
    }

    func showKey(wallet: WalletSnapshot, specificAccount: WalletAccount?, authorization: WalletAuthenticationGrant, initialBackupToken: SecretAlertPresentation.Token? = nil) {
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
        let showingMnemonic = wallet.isMnemonic && specificAccount == nil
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
                if showingMnemonic {
                    secret = try await walletsManager.exportMnemonic(wallet: wallet, authorization: authorization)
                } else {
                    secret = try await walletsManager.exportPrivateKey(wallet: wallet, account: specificAccount, authorization: authorization)
                }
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
            secretPresentation.show(secret, title: showingMnemonic ? Strings.secretWords : Strings.privateKey, token: token,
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
        let importViewController = ImportViewController(access: walletAccess)
        present(importViewController.inNavigationController, animated: true)
    }

    private func backupActionTitle(for wallet: WalletSnapshot) -> String {
        wallet.isMnemonic ? Strings.showSecretWords : Strings.showPrivateKey
    }

    private func verificationLimitMessage(for wallet: WalletSnapshot) -> String? {
        guard walletsManager.exceedsAutomaticVerificationLimit(wallet) else { return nil }
        if walletsManager.offersWalletRecovery { return Strings.walletRecoveryAvailable }
        guard walletsManager.isStoreReady else { return nil }
        return String(format: Strings.walletVerificationLimitFormat, backupActionTitle(for: wallet))
    }

    private func showActionsForWallet(wallet: WalletSnapshot, headerView: AccountsHeaderView) {
        guard canStartWalletAction, presentedViewController == nil, beginWalletAction() else { return }
        if walletsManager.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet); return }
        let currentName = ApplicationServices.shared.metadata.getWalletName(wallet: wallet)

        let actionSheet = UIAlertController(title: currentName ?? Strings.multicoinWallet,
                                            message: verificationLimitMessage(for: wallet), preferredStyle: .actionSheet)
        actionSheet.popoverPresentationController?.sourceView = headerView
        actionSheet.popoverPresentationController?.sourceRect = headerView.bounds

        let editAction = UIAlertAction(title: Strings.editAccounts, style: .default) { [weak self] _ in
            guard let self, beginStoreAction(), let current = walletsManager.currentWallet(id: wallet.id),
                  current.hasSameAccountSource(as: wallet), walletsManager.canEdit(current) else { return }
            let editAccountsViewController = EditAccountsViewController(wallet: current, walletsManager: walletsManager, access: walletAccess)
            present(editAccountsViewController.inNavigationController, animated: true)
        }

        let nameActionTitle = currentName == nil ? Strings.setName : Strings.editName
        let nameAction = UIAlertAction(title: nameActionTitle, style: .default) { [weak self] _ in
            self?.editName(for: wallet)
        }

        let showKeyAction = UIAlertAction(title: backupActionTitle(for: wallet), style: .default) { [weak self] _ in
            self?.didTapExportWallet(wallet, specificAccount: nil)
        }

        let removeAction = UIAlertAction(title: Strings.removeWallet, style: .destructive) { [weak self] _ in
            self?.beginRemoval(wallet: wallet)
        }

        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)

        trackWalletActions(for: wallet, sheet: actionSheet, store: [editAction, removeAction], names: [nameAction], exports: [showKeyAction])
        actionSheet.addAction(editAction)
        actionSheet.addAction(nameAction)
        actionSheet.addAction(showKeyAction)
        actionSheet.addAction(removeAction)
        actionSheet.addAction(cancelAction)
        present(actionSheet, animated: true)
    }

    private func editName(for wallet: WalletSnapshot, account: WalletAccount? = nil) {
        guard canStartWalletAction, nameSaveTask == nil, walletsManager.canRename(wallet, account: account), beginWalletAction(), viewIfLoaded?.window != nil else { return }
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        let initialName = if let account {
            account.name(walletId: wallet.id)
        } else {
            ApplicationServices.shared.metadata.getWalletName(wallet: wallet)
        }
        let alert = UIAlertController(title: initialName == nil ? Strings.setName : Strings.editName,
                                      message: nil, preferredStyle: .alert)
        alert.addTextField {
            $0.text = initialName
            $0.placeholder = account?.croppedAddress ?? Strings.multicoinWallet
        }
        alert.addAction(UIAlertAction(title: Strings.ok, style: .default) { [weak self, weak alert] _ in
            guard let self, let alert else { return }
            let name = alert.textFields?.first?.text ?? ""
            confirmRename(wallet, account: account, from: initialName, to: name) { session in
                try await ApplicationServices.shared.rename(wallet, account: account, to: name, access: session)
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
        guard nameSaveTask == nil, beginWalletAction(), name != (initialName ?? ""), canPresent(in: nil),
              let scene = viewIfLoaded?.window?.windowScene, let session = access.session else { return }
        pendingNameSaveFailureScene = nil
        setNameFailureVisible(false)
        nameSaveTask = Task { [weak self, weak scene] in
            defer {
                self?.nameSaveTask = nil
                self?.updateWalletActions()
            }
            guard !Task.isCancelled, scene != nil, self?.validateCurrentAccess() == true else { return }
            guard self?.walletsManager.canRename(wallet, account: account) == true else {
                self?.recordNameSaveFailure(in: scene)
                return
            }
            do {
                guard try self?.requireCurrentAccess() === session else { return }
                try await rename(session)
            } catch {
                guard !(error is CancellationError) else { return }
                self?.recordNameSaveFailure(in: scene)
            }
        }
        updateWalletActions()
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
            didTapExportWallet(wallet, specificAccount: nil)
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
        let canUseAddress = walletsManager.canUsePublicAccount(account, wallet: wallet)
        if !canUseAddress && !walletsManager.canExport(wallet) {
            if walletsManager.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet) }
            return
        }
        let message = canUseAddress ? account.address : verificationLimitMessage(for: wallet)
        let actionSheet = UIAlertController(title: account.coin.name, message: message, preferredStyle: .actionSheet)
        let anchor: UIView = cell ?? tableView
        actionSheet.popoverPresentationController?.sourceView = anchor
        actionSheet.popoverPresentationController?.sourceRect = anchor.bounds

        let showKeyAction = UIAlertAction(title: backupActionTitle(for: wallet), style: .default) { [weak self] _ in
            self?.didTapExportWallet(wallet, specificAccount: nil)
        }

        let removeTitle = wallet.isMnemonic ? Strings.removeAccount : Strings.removeWallet
        let removeAction = UIAlertAction(title: removeTitle, style: .destructive) { [weak self] _ in
            self?.beginRemoval(wallet: wallet, account: account)
        }

        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)

        if canUseAddress {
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

        let currentName = account.name(walletId: wallet.id)
        let nameActionTitle = currentName == nil ? Strings.setName : Strings.editName
        let nameAction = UIAlertAction(title: nameActionTitle, style: .default) { [weak self] _ in
            self?.editName(for: wallet, account: account)
        }
        actionSheet.addAction(nameAction)

        actionSheet.addAction(showKeyAction)
        var exports = [showKeyAction]
        if wallet.isMnemonic {
            let showPrivateKeyAction = UIAlertAction(title: Strings.showPrivateKey, style: .default) { [weak self] _ in
                self?.didTapExportWallet(wallet, specificAccount: account)
            }
            actionSheet.addAction(showPrivateKeyAction)
            exports.append(showPrivateKeyAction)
        }
        trackWalletActions(for: wallet, sheet: actionSheet, account: account, store: [removeAction], names: [nameAction], exports: exports)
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
        removal.confirm(confirmation, credentials: ApplicationServices.shared.credentials, validate: { [weak self, weak scene] in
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
        walletMutationTask = Task { [weak self, walletsManager] in
            defer { self?.walletMutationTask = nil }
            guard !Task.isCancelled, self?.validateCurrentAccess() == true else { return }
            do {
                guard let session = try self?.requireCurrentAccess() else { return }
                try await edit.apply(to: walletsManager, access: session)
                guard let self, !Task.isCancelled, validateCurrentAccess() else { return }
                reloadData()
            } catch {
                guard let self, !Task.isCancelled, validateCurrentAccess() else { return }
                showMessageAlert(text: edit.scope.failureMessage(for: error))
            }
        }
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


    func didTapExportWallet(_ wallet: WalletSnapshot, specificAccount: WalletAccount?) {
        guard canStartWalletAction, walletsManager.canExport(wallet), beginWalletAction() else { return }
        let willExportMnemonic = wallet.isMnemonic && specificAccount == nil
        let title = willExportMnemonic ? Strings.secretWordsGiveFullAccess : Strings.privateKeyGivesFullAccess
        let alert = UIAlertController(title: title, message: specificAccount?.nameOrCroppedAddress(walletId: wallet.id), preferredStyle: .alert)
        let okAction = UIAlertAction(title: Strings.iUnderstandTheRisks, style: .default) { [weak self, weak alert] _ in
            self?.authenticateForExport(wallet, specificAccount: specificAccount, dismissing: alert)
        }
        trackWalletActions(for: wallet, exports: [okAction])
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        alert.addAction(cancelAction)
        alert.addAction(okAction)
        present(alert, animated: true)
    }

    func authenticateForExport(_ wallet: WalletSnapshot, specificAccount: WalletAccount?, dismissing warning: UIAlertController? = nil) {
        guard canStartWalletAction, walletsManager.canExport(wallet), beginWalletAction(), let confirmedSession = access.session,
              let scene = viewIfLoaded?.window?.windowScene else { return }
        let willExportMnemonic = wallet.isMnemonic && specificAccount == nil
        let reason = willExportMnemonic ? Strings.showSecretWords : Strings.showPrivateKey
        let passwordReason = willExportMnemonic ? Strings.toShowSecretWords : Strings.toShowPrivateKey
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
                challenge = try await walletsManager.makeExportChallenge(
                    wallet: wallet, account: specificAccount,
                    kind: willExportMnemonic ? .mnemonic : .privateKey
                )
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
                in: scene, reason: reason, passwordReason: passwordReason, challenge: challenge,
                isAvailable: { walletsManager.canExport(wallet) })
            guard let authorization, !Task.isCancelled, backupID == id, presentedViewController == nil, validateCurrentAccess(),
                  viewIfLoaded?.window?.windowScene === scene, validateSecretPresentation() else {
                authorization?.invalidate()
                return
            }
            showKey(wallet: wallet, specificAccount: specificAccount, authorization: authorization)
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
        let title = item.account.nameOrCroppedAddress(walletId: item.wallet.id)
        let needsRecovery = walletsManager.isWalletUnreadable(item.wallet) || walletsManager.exceedsAutomaticVerificationLimit(item.wallet)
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
            let title = ApplicationServices.shared.metadata.getWalletName(wallet: wallet) ?? Strings.multicoinWallet
            header.configure(title: title, enabled: walletsManager.canExportWallets) { [weak self, weak header] in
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

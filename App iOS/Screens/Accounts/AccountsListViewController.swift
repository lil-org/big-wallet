import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import UIKit

class AccountsListViewController: WalletAccessViewController, DataStateContainer {
    
    enum Section {
        case privateKeyWallets(cellModels: [CellModel])
        case mnemonicWallet(cellModels: [CellModel], walletIndex: Int)
        
        var items: [CellModel] {
            switch self {
            case let .mnemonicWallet(cellModels: cellModels, _):
                return cellModels
            case let .privateKeyWallets(cellModels: cellModels):
                return cellModels
            }
        }
    }
    
    enum CellModel {
        case mnemonicAccount(walletIndex: Int, accountIndex: Int)
        case privateKeyAccount(walletIndex: Int, account: WalletAccount)
    }
    
    private var sections = [Section]()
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
    private var customNetworkRecoveryTask: Task<Void, Never>?
    private var customNetworkRecoveryID: UUID?
    private var customNetworkRecoveryConfirmation: CheckedContinuation<Bool, Never>?
    private weak var customNetworkRecoveryAlert: UIAlertController?
    private var layoutTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var authenticationTask: Task<Void, Never>?
    private var keyExportTask: Task<Void, Never>?
    private var walletMutationTask: Task<Void, Never>?
    private var isMutatingWallet = false
    private struct Backup {
        let id = UUID()
        let initial: Bool
    }
    private var backup: Backup?
    private var canStartWalletAction: Bool {
        !isMutatingWallet && backup == nil && customNetworkRecoveryID == nil
    }
    private var nameSaveTask: Task<Void, Never>?
    private weak var pendingNameSaveFailureScene: UIWindowScene?
    private var isVisible = false
    private weak var walletActionSheet: UIAlertController?
    private var walletActions: (wallet: WalletSnapshot, account: WalletAccount?, store: [UIAlertAction], names: [UIAlertAction], exports: [UIAlertAction])?
    private var statusHeaderView: UIStackView?
    private var loadStatusView: UIStackView?
    private var loadStatusLabel: UILabel?
    private var loadSpinner: UIActivityIndicatorView?
    private(set) var loadRetryButton: UIButton?
    let nameSaveFailureLabel = UILabel()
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
        customNetworkRecoveryID == nil && canPresent(in: secretScene) && walletsManager.canExportWallets
    }

    private var wallets = [WalletSnapshot]()
    
    private var preferencesItem: UIBarButtonItem?
    private var addWalletItem: UIBarButtonItem?

    @IBOutlet weak var tableView: UITableView! {
        didSet {
            (tableView as? WalletActivityTableView)?.accessibilityInteraction = { [weak self] in
                self?.beginWalletAction() == true
            }
            tableView.delegate = self
            tableView.dataSource = self
            tableView.registerReusableCell(type: AccountTableViewCell.self)
            tableView.registerReusableHeaderFooter(type: AccountsHeaderView.self)
        }
    }
    
    isolated deinit {
        keyExportTask?.cancel()
        layoutTask?.cancel()
        loadTask?.cancel()
        authenticationTask?.cancel()
        walletMutationTask?.cancel()
        nameSaveTask?.cancel()
        customNetworkRecoveryTask?.cancel()
        customNetworkRecoveryConfirmation?.resume(returning: false)
        if sceneNotifications !== NotificationCenter.default { sceneNotifications.removeObserver(self) }
        NotificationCenter.default.removeObserver(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        cancelCustomNetworkRecovery()
        nameSaveFailureLabel.isHidden = true
        invalidateSecretPresentation()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        layoutTask?.cancel()
        let leaving = isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true
        if leaving {
            nameSaveTask?.cancel()
            pendingNameSaveFailureScene = nil
        }
        if leaving || view.window == nil {
            loadTask?.cancel()
            loadTask = nil
            cancelAuthenticationAndSecretPresentation()
            walletMutationTask?.cancel()
        }
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return screenshotMode ? true : super.prefersHomeIndicatorAutoHidden
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        configureAdaptiveLargeTitle(Strings.wallets, tableView: tableView)
        
        isModalInPresentation = true
        let addItem = UIBarButtonItem(barButtonSystemItem: .add, target: self, action: #selector(addWallet))
        let preferencesItem = UIBarButtonItem(image: Images.preferences, style: UIBarButtonItem.Style.plain, target: self, action: #selector(preferencesButtonTapped))
        self.addWalletItem = addItem
        self.preferencesItem = preferencesItem
        navigationItem.rightBarButtonItems = [addItem, preferencesItem]
        configureDataState(.noData, description: Strings.nothingHere, buttonTitle: Strings.addWallet) { [weak self] in
            self?.addWallet()
        }
        configureDataState(.failedToLoad, description: Strings.failedToLoad, buttonTitle: Strings.tryAgain) { [weak self] in
            self?.retryWalletLoad()
        }
        dataStateShouldMoveWithKeyboard(false)
        setupLoadStatus()
        reloadData()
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

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let status = statusHeaderView.flatMap { header in
            header.arrangedSubviews.allSatisfy(\.isHidden) ? nil : header
        }
        updateAdaptiveLargeTitleLayout(Strings.wallets, tableView: tableView, accessory: status)
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        layoutTask?.cancel()
        layoutTask = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.navigationController?.navigationBar.sizeToFit()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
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
        cancelCustomNetworkRecovery()
        cancelAuthenticationAndSecretPresentation()
        walletMutationTask?.cancel()
        walletMutationTask = nil
        nameSaveTask?.cancel()
        pendingNameSaveFailureScene = nil
        nameSaveFailureLabel.isHidden = true
        loadTask?.cancel()
        loadTask = nil
        layoutTask?.cancel()
    }
    
    private func walletForIndexPath(_ indexPath: IndexPath) -> WalletSnapshot {
        let section = sections[indexPath.section]
        let items = section.items
        
        guard !items.isEmpty else {
            if case let .mnemonicWallet(_, walletIndex) = section {
                return wallets[walletIndex]
            } else {
                fatalError("no wallet")
            }
        }
        
        let item = items[indexPath.row]
        switch item {
        case let .mnemonicAccount(walletIndex: walletIndex, accountIndex: _):
            return wallets[walletIndex]
        case let .privateKeyAccount(walletIndex: walletIndex, account: _):
            return wallets[walletIndex]
        }
    }
    
    private func accountForIndexPath(_ indexPath: IndexPath) -> WalletAccount {
        let item = sections[indexPath.section].items[indexPath.row]
        switch item {
        case let .mnemonicAccount(walletIndex: walletIndex, accountIndex: accountIndex):
            return wallets[walletIndex].accounts[accountIndex]
        case let .privateKeyAccount(walletIndex: _, account: account):
            return account
        }
    }
    
    private func updateCellModels() {
        wallets = walletsManager.walletsForDisplay
        sections = []
        var privateKeyAccountCellModels = [CellModel]()
        
        for index in 0..<wallets.count {
            let wallet = wallets[index]
            
            guard wallet.isMnemonic else {
                if let account = wallet.accounts.first {
                    privateKeyAccountCellModels.append(.privateKeyAccount(walletIndex: index, account: account))
                }
                continue
            }
            
            let accounts = wallet.accounts
            let cellModels = (0..<accounts.count).map { CellModel.mnemonicAccount(walletIndex: index, accountIndex: $0) }
            sections.append(.mnemonicWallet(cellModels: cellModels, walletIndex: index))
        }
        
        if !privateKeyAccountCellModels.isEmpty {
            sections.append(.privateKeyWallets(cellModels: privateKeyAccountCellModels))
        }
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
            dataState = sections.isEmpty ? .noData : .hasData
        } else if sections.isEmpty {
            dataState = failed ? .failedToLoad : .loading
        } else {
            dataState = .hasData
        }
        let hasUnreadableWallets = ready && wallets.contains(where: walletsManager.isWalletUnreadable)
        let needsCheck = ready && wallets.contains(where: walletsManager.needsWalletCheck)
        let canRetry = failed || hasUnreadableWallets || needsCheck
        let exceedsLimit = ready && !canRetry && wallets.contains(where: walletsManager.exceedsAutomaticVerificationLimit)
        let showStatus = !sections.isEmpty && (!ready || canRetry || exceedsLimit)
        loadStatusView?.isHidden = !showStatus
        if hasUnreadableWallets {
            loadStatusLabel?.text = Strings.walletUnlockRecovery
        } else if walletsManager.offersWalletRecovery {
            loadStatusLabel?.text = Strings.walletRecoveryAvailable
        } else if exceedsLimit {
            loadStatusLabel?.text = wallets.count == 1
                ? verificationLimitMessage(for: wallets[0])
                : Strings.walletVerificationLimitSummary
        } else {
            loadStatusLabel?.text = failed || needsCheck ? Strings.failedToLoad : Strings.loading
        }
        loadRetryButton?.isHidden = !(showStatus && canRetry)
        loadRetryButton?.isEnabled = canRetry && loadTask == nil
        let showProgress = showStatus && ((!ready && !failed) || loadTask != nil)
        if showProgress { loadSpinner?.startAnimating() }
        else { loadSpinner?.stopAnimating() }
        view.setNeedsLayout()
        tableView.isScrollEnabled = !sections.isEmpty
        addWalletItem?.isEnabled = ready && view.isUserInteractionEnabled
        updateWalletActions()
        for section in sections.indices {
            (tableView.headerView(forSection: section) as? AccountsHeaderView)?.setEditButtonEnabled(walletsManager.canExportWallets)
        }
    }

    private func setupLoadStatus() {
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        let spinner = UIActivityIndicatorView(style: .medium)
        let button = UIButton(type: .system)
        button.setTitle(Strings.tryAgain, for: .normal)
        button.accessibilityIdentifier = "wallet-load-retry"
        button.addTarget(self, action: #selector(retryWalletLoad), for: .touchUpInside)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        let status = UIStackView(arrangedSubviews: [spinner, label, button])
        status.axis = .horizontal
        status.alignment = .center
        status.spacing = 12
        nameSaveFailureLabel.font = .preferredFont(forTextStyle: .subheadline)
        nameSaveFailureLabel.adjustsFontForContentSizeCategory = true
        nameSaveFailureLabel.textColor = .systemRed
        nameSaveFailureLabel.numberOfLines = 0
        nameSaveFailureLabel.text = Strings.failedToSaveName
        nameSaveFailureLabel.isHidden = true
        let header = UIStackView(arrangedSubviews: [status, nameSaveFailureLabel])
        header.axis = .vertical
        header.spacing = 8
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
        header.backgroundColor = .secondarySystemGroupedBackground
        statusHeaderView = header
        loadStatusView = status
        loadStatusLabel = label
        loadSpinner = spinner
        loadRetryButton = button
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

    @objc private func retryWalletLoad() {
        guard beginWalletAction() else { return }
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
        let wasShowingRetry = loadRetryButton?.isHidden == false
        updateCellModels()
        tableView.reloadData()
        updateDataState()
        if !wasShowingRetry, loadRetryButton?.isHidden == false, let status = loadStatusView {
            view.layoutIfNeeded()
            let rect = status.convert(status.bounds, to: tableView).insetBy(dx: 0, dy: -view.safeAreaInsets.top)
            tableView.scrollRectToVisible(rect, animated: false)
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
        guard customNetworkRecoveryID == nil, !isMutatingWallet, backup?.initial != true,
              presentedViewController == nil || presentedViewController === preferences,
              beginWalletAction(), canPresent(in: nil),
              let scene = viewIfLoaded?.window?.windowScene, let session = access.session else { return }
        let id = UUID()
        customNetworkRecoveryID = id
        cancelAuthenticationAndSecretPresentation()
        guard canContinueCustomNetworkRecovery(id: id, session: session, scene: scene),
              presentedViewController == nil || presentedViewController === preferences else {
            finishCustomNetworkRecovery(id: id)
            return
        }
        let prepare = prepareCustomNetworkRecovery
        let recover = recoverCustomNetworks
        customNetworkRecoveryTask = Task { [weak self, weak scene] in
            defer { self?.finishCustomNetworkRecovery(id: id) }
            if let preferences {
                await withCheckedContinuation { continuation in
                    preferences.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
                }
            }
            guard self?.canContinueCustomNetworkRecovery(id: id, session: session, scene: scene) == true,
                  self?.presentedViewController == nil else { return }
            do {
                guard try self?.requireCurrentAccess() === session else { return }
                let recovery = try await prepare(session)
                guard let self, canContinueCustomNetworkRecovery(id: id, session: session, scene: scene),
                      presentedViewController == nil else { return }
                guard let recovery else {
                    showMessageAlert(text: Strings.customNetworksReady, message: Strings.customNetworksNoRepairNeeded)
                    return
                }
                let confirmed = await withCheckedContinuation { continuation in
                    customNetworkRecoveryConfirmation = continuation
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
                guard confirmed, canContinueCustomNetworkRecovery(id: id, session: session, scene: scene),
                      presentedViewController == nil else { return }
                try await recover(recovery, session)
                guard canContinueCustomNetworkRecovery(id: id, session: session, scene: scene),
                      presentedViewController == nil else { return }
                showMessageAlert(text: Strings.customNetworksReset, message: Strings.customNetworksCanBeAddedAgain)
            } catch {
                guard let self, !(error is CancellationError),
                      canContinueCustomNetworkRecovery(id: id, session: session, scene: scene),
                      presentedViewController == nil else { return }
                let message = switch error {
                case CustomNetworkRecoveryError.changed: Strings.customNetworkRecoveryChanged
                default: Strings.customNetworkRecoveryRetry
                }
                showMessageAlert(text: Strings.customNetworkRecoveryFailed, message: message)
            }
        }
        updateWalletMutationPresentation()
    }

    func completeCustomNetworkRecoveryConfirmation(_ confirmed: Bool, id: UUID? = nil) {
        if let id, customNetworkRecoveryID != id { return }
        guard let continuation = customNetworkRecoveryConfirmation else { return }
        customNetworkRecoveryConfirmation = nil
        let accepted = confirmed && beginWalletAction()
        let alert = customNetworkRecoveryAlert
        customNetworkRecoveryAlert = nil
        guard let alert else { continuation.resume(returning: false); return }
        alert.dismissAfterCurrentTransition(animated: true) { continuation.resume(returning: accepted) }
    }

    private func canContinueCustomNetworkRecovery(id: UUID, session: WalletAccessSession, scene: UIWindowScene?) -> Bool {
        !Task.isCancelled && customNetworkRecoveryID == id && access.session === session && scene != nil && canPresent(in: scene)
    }

    private func finishCustomNetworkRecovery(id: UUID) {
        guard customNetworkRecoveryID == id else { return }
        customNetworkRecoveryID = nil
        customNetworkRecoveryTask = nil
        updateWalletMutationPresentation()
    }

    private func cancelCustomNetworkRecovery() {
        customNetworkRecoveryTask?.cancel()
        customNetworkRecoveryTask = nil
        customNetworkRecoveryID = nil
        completeCustomNetworkRecoveryConfirmation(false)
        updateWalletMutationPresentation()
    }
    
    @objc private func addWallet() {
        guard beginStoreAction() else { return }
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
        guard beginStoreAction(), let token = beginSecretPresentation(initial: true) else { return }
        performWalletMutation(revealToken: token) { [walletsManager] session in
            try await walletsManager.createWallet(access: session)
        }
    }
    

    func showKey(wallet: WalletSnapshot, specificAccount: WalletAccount?, authorization: WalletAuthenticationGrant, initialBackupToken: SecretAlertPresentation.Token? = nil) {
        guard customNetworkRecoveryID == nil, validateCurrentAccess(), walletsManager.canExport(wallet),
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

    private func beginBackup(initial: Bool) -> UUID {
        let next = Backup(initial: initial)
        backup = next
        updateWalletMutationPresentation()
        return next.id
    }

    private func finishBackup(_ id: UUID) {
        guard backup?.id == id else { return }
        backup = nil
        updateWalletMutationPresentation()
    }

    func beginSecretPresentation(initial: Bool = false, onEnd: (() -> Void)? = nil) -> SecretAlertPresentation.Token? {
        guard customNetworkRecoveryID == nil else { return nil }
        keyExportTask?.cancel()
        keyExportTask = nil
        secretScene = viewIfLoaded?.window?.windowScene
        let id = beginBackup(initial: initial)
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
        let id = backup?.id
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
        let importViewController = instantiate(ImportViewController.self, from: .main)
        importViewController.access = access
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
        guard canStartWalletAction, beginWalletAction() else { return }
        if walletsManager.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet); return }
        let currentName = ApplicationServices.shared.metadata.getWalletName(wallet: wallet)
        
        let actionSheet = UIAlertController(title: currentName ?? Strings.multicoinWallet,
                                            message: verificationLimitMessage(for: wallet), preferredStyle: .actionSheet)
        actionSheet.popoverPresentationController?.sourceView = headerView.editSectionButton
        actionSheet.popoverPresentationController?.sourceRect = headerView.editSectionButton.bounds
        
        let editAction = UIAlertAction(title: Strings.editAccounts, style: .default) { [weak self] _ in
            guard let self, beginStoreAction(), let current = walletsManager.currentWallet(id: wallet.id),
                  current.hasSameAccountSource(as: wallet), walletsManager.canEdit(current) else { return }
            let editAccountsViewController = instantiate(EditAccountsViewController.self, from: .main)
            editAccountsViewController.wallet = current
            editAccountsViewController.access = access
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
            self?.askBeforeRemoving(wallet: wallet)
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
        nameSaveFailureLabel.isHidden = true
        view.setNeedsLayout()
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
        nameSaveFailureLabel.isHidden = true
        view.setNeedsLayout()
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
        nameSaveFailureLabel.isHidden = false
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let rect = nameSaveFailureLabel.convert(nameSaveFailureLabel.bounds, to: tableView)
        tableView.scrollRectToVisible(rect.insetBy(dx: 0, dy: -view.safeAreaInsets.top), animated: false)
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

    private func showActionsForAccount(_ account: WalletAccount, wallet: WalletSnapshot, cell: AccountTableViewCell?) {
        guard canStartWalletAction, beginWalletAction() else { return }
        let canUseAddress = walletsManager.canUsePublicAccount(account, wallet: wallet)
        if !canUseAddress && !walletsManager.canExport(wallet) {
            if walletsManager.isWalletUnreadable(wallet) { showUnlockRecovery(for: wallet) }
            return
        }
        let message = canUseAddress ? account.address : verificationLimitMessage(for: wallet)
        let actionSheet = UIAlertController(title: account.coin.name, message: message, preferredStyle: .actionSheet)
        let sourceView = cell?.moreButton ?? cell
        actionSheet.popoverPresentationController?.sourceView = sourceView
        actionSheet.popoverPresentationController?.sourceRect = sourceView?.bounds ?? .zero
        
        let showKeyAction = UIAlertAction(title: backupActionTitle(for: wallet), style: .default) { [weak self] _ in
            self?.didTapExportWallet(wallet, specificAccount: nil)
        }
        
        let removeTitle = wallet.isMnemonic ? Strings.removeAccount : Strings.removeWallet
        let removeAction = UIAlertAction(title: removeTitle, style: .destructive) { [weak self] _ in
            if wallet.isMnemonic {
                self?.attemptToRemoveAccount(account, fromWallet: wallet)
            } else {
                self?.askBeforeRemoving(wallet: wallet)
            }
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
    
    private func attemptToRemoveAccount(_ account: WalletAccount, fromWallet wallet: WalletSnapshot) {
        guard beginStoreAction(), !walletsManager.isWalletUnreadable(wallet) else { return }
        guard wallet.accounts.count > 1 else {
            askBeforeRemoving(wallet: wallet, lastAccount: account)
            return
        }
        
        performWalletMutation { [walletsManager] session in
            try await walletsManager.update(wallet: wallet, removeAccounts: [account], access: session)
            return nil
        }
    }
    
    private func askBeforeRemoving(wallet: WalletSnapshot, lastAccount: WalletAccount? = nil) {
        guard beginStoreAction() else { return }
        let alert = UIAlertController(
            title: lastAccount != nil ? Strings.removingTheLastAccount : Strings.removedWalletsCantBeRecovered,
            message: lastAccount != nil ? Strings.removedWalletsCantBeRecovered : nil, preferredStyle: .alert)
        let removeAction = UIAlertAction(title: Strings.removeAnyway, style: .destructive) { [weak self] _ in
            self?.authenticateForRemoval(wallet, lastAccount: lastAccount)
        }
        let cancelAction = UIAlertAction(title: Strings.cancel, style: .cancel)
        alert.addAction(cancelAction)
        alert.addAction(removeAction)
        present(alert, animated: true)
    }

    func authenticateForRemoval(_ wallet: WalletSnapshot, lastAccount: WalletAccount? = nil) {
        guard beginStoreAction(), let scene = viewIfLoaded?.window?.windowScene else { return }
        authenticationTask?.cancel()
        authenticationTask = Task { [weak self, weak scene] in
            guard let self, let scene, !Task.isCancelled, validateCurrentAccess() else { return }
            let credentials = ApplicationServices.shared.credentials
            let challenge = credentials.makeWalletAccessChallenge()
            defer { challenge.invalidate() }
            let authorization = await authenticateForStoreAction(
                in: scene, reason: Strings.removeWallet, passwordReason: Strings.toRemoveWallet, challenge: challenge,
                isAvailable: { walletsManager.isStoreReady })
            guard let authorization else { return }
            defer { authorization.invalidate() }
            guard let session = credentials.accessSession(authorization: authorization) else { return }
            defer { session.invalidate() }
            removeWallet(wallet, lastAccount: lastAccount)
        }
    }
    
    private func removeWallet(_ wallet: WalletSnapshot, lastAccount: WalletAccount?) {
        guard beginStoreAction() else { return }
        performWalletMutation(failureMessage: Strings.failedToRemoveWallet) { [walletsManager] session in
            try await walletsManager.delete(wallet: wallet, requiringSoleAccount: lastAccount, access: session)
            return nil
        }
    }

    private func performWalletMutation(
        failureMessage: String = Strings.somethingWentWrong,
        revealToken: SecretAlertPresentation.Token? = nil,
        _ operation: @escaping @MainActor (WalletAccessSession) async throws -> WalletSnapshot?
    ) {
        guard validateCurrentAccess(), walletsManager.isStoreReady,
              revealToken.map({ backup?.initial == true && secretPresentation.validate($0) }) ?? canStartWalletAction else {
            if let revealToken { secretPresentation.invalidate(ifCurrent: revealToken) }
            return
        }
        setWalletMutationActive(true)
        walletMutationTask = Task { [weak self] in
            guard let self else { return }
            defer { setWalletMutationActive(false) }
            guard !Task.isCancelled, validateCurrentAccess() else {
                if let revealToken { secretPresentation.invalidate(ifCurrent: revealToken) }
                return
            }
            do {
                let session = try requireCurrentAccess()
                let created = try await operation(session)
                guard !Task.isCancelled, validateCurrentAccess() else {
                    if let revealToken { secretPresentation.invalidate(ifCurrent: revealToken) }
                    return
                }
                reloadData()
                if let revealToken {
                    guard let created, secretPresentation.validate(revealToken) else {
                        secretPresentation.invalidate(ifCurrent: revealToken)
                        return
                    }
                    let authorization = await walletsManager.takeInitialBackupAuthorization(wallet: created)
                    guard !Task.isCancelled, validateCurrentAccess(), secretPresentation.validate(revealToken),
                          walletsManager.canExport(created) else {
                        authorization?.invalidate()
                        secretPresentation.invalidate(ifCurrent: revealToken)
                        return
                    }
                    guard let authorization else {
                        secretPresentation.finish(revealToken, copying: false)
                        showBackupFailure(initial: true)
                        return
                    }
                    showKey(wallet: created, specificAccount: nil, authorization: authorization, initialBackupToken: revealToken)
                }
            } catch {
                if let revealToken { secretPresentation.finish(revealToken, copying: false) }
                guard !Task.isCancelled, validateCurrentAccess() else { return }
                setWalletMutationActive(false)
                let message = switch error {
                case WalletsManager.Error.lastAccountChanged, WalletsManager.Error.accountSourceChanged: Strings.reviewChanged
                default: failureMessage
                }
                showMessageAlert(text: message)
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

    private func setWalletMutationActive(_ active: Bool) {
        isMutatingWallet = active
        updateWalletMutationPresentation()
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
        authenticationTask?.cancel()
        let id = beginBackup(initial: false)
        authenticationTask = Task { [weak self, weak scene, walletsManager] in
            defer { self?.finishBackup(id) }
            if let warning {
                await withCheckedContinuation { continuation in
                    warning.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
                }
            }
            guard let self, let scene, !Task.isCancelled, backup?.id == id, access.session === confirmedSession, canPresent(in: scene),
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
            guard !Task.isCancelled, backup?.id == id, canPresent(in: scene), presentedViewController == nil,
                  walletsManager.canExport(wallet) else { challenge.invalidate(); return }
            let authorization = await authenticateForStoreAction(
                in: scene, reason: reason, passwordReason: passwordReason, challenge: challenge,
                isAvailable: { walletsManager.canExport(wallet) })
            guard let authorization, !Task.isCancelled, backup?.id == id, presentedViewController == nil, validateCurrentAccess(),
                  viewIfLoaded?.window?.windowScene === scene, validateSecretPresentation() else {
                authorization?.invalidate()
                return
            }
            showKey(wallet: wallet, specificAccount: specificAccount, authorization: authorization)
        }
    }
    
}

extension AccountsListViewController: UITableViewDelegate {
    
    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        guard hasCurrentWalletPresentation, walletsManager.isStoreReady, sections.indices.contains(indexPath.section),
              sections[indexPath.section].items.indices.contains(indexPath.row) else { return false }
        return walletsManager.canEdit(walletForIndexPath(indexPath))
    }
    
    func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, beginStoreAction() else { return }
        let wallet = walletForIndexPath(indexPath)
        guard walletsManager.canEdit(wallet) else { return }
        let account = accountForIndexPath(indexPath)
        
        if wallet.isMnemonic {
            attemptToRemoveAccount(account, fromWallet: wallet)
        } else {
            askBeforeRemoving(wallet: wallet)
        }
    }
    
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard beginWalletAction() else { return }
        tableView.deselectRow(at: indexPath, animated: true)
        let wallet = walletForIndexPath(indexPath)
        let account = accountForIndexPath(indexPath)
        showActionsForAccount(account, wallet: wallet, cell: tableView.cellForRow(at: indexPath) as? AccountTableViewCell)
    }
    
    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        return 15
    }
    
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        return 37
    }
    
}

extension AccountsListViewController: UITableViewDataSource {

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return sections[section].items.count
    }
    
    func numberOfSections(in tableView: UITableView) -> Int {
        return sections.count
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCellOfType(AccountTableViewCell.self, for: indexPath)
        let account = accountForIndexPath(indexPath)
        let wallet = walletForIndexPath(indexPath)
        let title = account.nameOrCroppedAddress(walletId: wallet.id)
        let needsRecovery = walletsManager.isWalletUnreadable(wallet) || walletsManager.exceedsAutomaticVerificationLimit(wallet)
        cell.setup(title: needsRecovery ? "⚠️ " + title : title,
                   image: account.image,
                   delegate: self)
        
        return cell
    }
    
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let item = sections[section]
        let title: String
        let showsButton: Bool
        switch item {
        case .privateKeyWallets:
            title = Strings.privateKeyWallets
            showsButton = false
        case .mnemonicWallet(_, let index):
            let wallet = wallets[index]
            let name = ApplicationServices.shared.metadata.getWalletName(wallet: wallet)
            title = name ?? Strings.multicoinWallet
            showsButton = true
        }
        
        let headerView = tableView.dequeueReusableHeaderFooterOfType(AccountsHeaderView.self)
        headerView.set(title: title, showsButton: showsButton, sectionIndex: section, delegate: self)
        headerView.setEditButtonEnabled(walletsManager.canExportWallets)
        return headerView
    }
    
}

extension AccountsListViewController: AccountsHeaderViewDelegate {
    
    func didTapEditButton(_ sender: AccountsHeaderView, sectionIndex: Int) {
        guard walletsManager.canExportWallets, beginWalletAction(), sections.indices.contains(sectionIndex),
              case .mnemonicWallet(_, let walletIndex) = sections[sectionIndex] else { return }
        showActionsForWallet(wallet: wallets[walletIndex], headerView: sender)
    }
    
}

extension AccountsListViewController: AccountTableViewCellDelegate {
    
    func didTapMoreButton(accountCell: AccountTableViewCell) {
        guard beginWalletAction(), let indexPath = tableView.indexPath(for: accountCell) else { return }
        showActionsForAccount(accountForIndexPath(indexPath), wallet: walletForIndexPath(indexPath), cell: accountCell)
    }
    
}

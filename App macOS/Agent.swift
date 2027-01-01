import WalletFlows
import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa
#if BW_SAFARI_VM_TESTING
import SafariServices
#endif

struct PendingWalletOpenIntent {
    private(set) var isPending = false

    mutating func record() {
        isPending = true
    }

    mutating func cancel() {
        isPending = false
    }

    mutating func consume() -> Bool {
        let shouldOpenWallet = isPending
        isPending = false
        return shouldOpenWallet
    }
}

@MainActor
final class NativeApprovalWindowCloseObserver {

    private let onClose: () -> Void
    private var notificationObserver: NSObjectProtocol?
    private var isEnabled = true

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    func observe(_ window: NSWindow) {
        removeNotificationObserver()
        guard isEnabled else { return }
        notificationObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isEnabled else { return }
                self.onClose()
            }
        }
    }

    func disable() {
        isEnabled = false
        removeNotificationObserver()
    }

    private func removeNotificationObserver() {
        guard let notificationObserver else { return }
        NotificationCenter.default.removeObserver(notificationObserver)
        self.notificationObserver = nil
    }

    isolated deinit {
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
        }
    }

}

@MainActor
class Agent: NSObject, WalletAccessObserver {
    
    enum FinishedApprovalWindowAction: Equatable {
        case none
        case close
        case closeAndActivate
    }

    @MainActor
    struct ApprovalServices {
        let wallets: WalletsManager
        let names: AccountNames
        let networks: Networks
        let transactions: ApproveTransactionViewController.Services
        let messages: AuthorityMessages
#if BW_SAFARI_VM_TESTING
        var observeRetirement: ((RequestHandle, String) -> Void)?
#endif
    }

    @MainActor
    final class ActiveApproval {
        typealias Authentication = @MainActor (NSWindow?, AuthenticationReason, WalletAuthenticationChallenge, NativeApprovalReview) async -> WalletAuthenticationResult
        private let authenticate: Authentication
        private let services: ApprovalServices
        let coordinator: NativeApprovalCoordinator
        let walletAccess: NativeWalletAccess
        private let unlockWallet: (WalletWindowController) -> Void
        private lazy var windowCloseObserver = NativeApprovalWindowCloseObserver { [weak self] in
            guard let self else { return }
            isDismissed = true
            coordinator.reject()
#if BW_SAFARI_VM_TESTING
            services.observeRetirement?(coordinator.handle, fixtureWindowIdentifier)
#endif
        }
#if BW_SAFARI_VM_TESTING
        private var fixtureWindowIdentifier = ""
#endif
        private(set) var isDismissed = false
        private var lastRenderedRevision: UInt64?
        private(set) var isRetired = false
        var windowController: WalletWindowController? {
            didSet {
                guard !isRetired else { return }
                windowController?.bindAccess(walletAccess.controller) { [weak windowController, unlockWallet] in
                    if let windowController { unlockWallet(windowController) }
                }
                if let window = windowController?.window {
#if BW_SAFARI_VM_TESTING
                    fixtureWindowIdentifier = "safari.approval.window.\(UUID().uuidString)"
                    window.setAccessibilityIdentifier(fixtureWindowIdentifier)
#endif
                    windowCloseObserver.observe(window)
                }
            }
        }

        init(coordinator: NativeApprovalCoordinator, access: WalletAccessController, services: ApprovalServices,
             authenticate: @escaping Authentication = { await Window.authenticate(in: $0, reason: $1, challenge: $2, review: $3) },
             unlock: @escaping (WalletWindowController) -> Void = { _ in }) {
            self.services = services
            self.authenticate = authenticate
            self.coordinator = coordinator
            walletAccess = NativeWalletAccess(access)
            unlockWallet = unlock
        }

        private func validateActions(for review: NativeApprovalReview) -> Bool {
            walletAccess.validateCurrentAccess() && !isRetired && review.isActive
        }

        func activate() {
            guard walletAccess.validateCurrentAccess(), !isRetired else { return }
            guard let windowController,
                  windowController.window != nil else {
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            Window.reactivateWindow(windowController)
        }

        func restorePresentation() -> Bool {
            guard !isRetired else { return false }
            if let windowController, !windowController.prepareToReopen(access: walletAccess) { return false }
            isDismissed = false
            return true
        }

        func beginRenderingCurrentPresentation(
            allowNewWaitingWindow: Bool = false
        ) -> NativeApprovalCoordinator.PresentationSnapshot? {
            guard walletAccess.hasCurrentPresentation, !isRetired,
                  let snapshot = coordinator.currentPresentation,
                  snapshot.revision != lastRenderedRevision,
                  !isDismissed || snapshot.presentation.isTerminal else { return nil }
            if case .waiting = snapshot.presentation,
               windowController == nil, !allowNewWaitingWindow { return nil }
            lastRenderedRevision = snapshot.revision
            return snapshot
        }

        private func retire() {
            guard !isRetired else { return }
            isRetired = true
            windowCloseObserver.disable()
        }

        func detachForWalletLock() -> WalletWindowController? {
            retire()
            let controller = windowController
            windowController = nil
            return controller
        }
    }

#if BW_SAFARI_VM_TESTING
    private static var didRequestSafariVMExtensionState = false
#endif
    private var isReady = false
    private let credentialDependencies: StartupCredentialCoordinator.Dependencies
    private let walletList: WalletListServices
    private let approvalServices: ApprovalServices
    private let access: WalletAccessController
    private let makeApprovalCoordinator: @MainActor (RequestHandle, NativeDeliveryNonce) -> NativeApprovalCoordinator
    private var hasLiveApprovalAwaitingAccess: Bool {
        approvalInbox.coordinators.contains(where: \.canResumeAuthentication)
    }
    private var needsStartupAccess: Bool {
        pendingWalletOpenIntent.isPending || hasLiveApprovalAwaitingAccess
    }
    private lazy var startupCredentials = StartupCredentialCoordinator(
        dependencies: credentialDependencies,
        needsAccess: { [weak self] in self?.needsStartupAccess == true }
    ) { [weak self] event in
        guard let self else { return }
        switch event {
        case .unlockRequested:
            pendingWalletOpenIntent.record()
        case .authenticated:
            guard activateAwaitingApprovals() else { return }
            if pendingWalletOpenIntent.consume() { showWallet() }
            else { closeLockedWindows() }
#if BW_SAFARI_VM_TESTING
            recordSafariVMExtensionState()
#endif
        case .cancelled:
            pendingWalletOpenIntent.cancel()
            cancelPendingApprovals()
        case .setupRequiredInDockApp:
            cancelPendingApprovals()
        case .handedOff:
            pendingWalletOpenIntent.cancel()
        }
    }
    private var walletWindowController: WalletWindowController?
    private var lockedApprovalWindows = [WalletWindowController]()
    private var pendingWalletOpenIntent = PendingWalletOpenIntent()
    private var nativeDeliveryOwner: NativeDeliveryOwner?
    private var approvalInbox = ApprovalInbox<ActiveApproval>()

#if BW_SAFARI_VM_TESTING
    @MainActor
    private final class SafariVMActivationPreparationProbe {
        private let preparation: SafariVMFixtures.ActivationPreparation
        private let fixtures = SafariVMFixtures.shared
        private let deadline = Date().addingTimeInterval(15 * 60)
        private var running = true
        private var queryInFlight = false

        init(_ preparation: SafariVMFixtures.ActivationPreparation) {
            self.preparation = preparation
        }

        private var isActive: Bool {
            running && Date() < deadline && fixtures.matchesActivationPreparation(preparation)
        }

        func run() async {
            defer { running = false }
            guard isActive else { return }
            openPreferencesIfRequested()
            while !Task.isCancelled && isActive {
                if !queryInFlight { query() }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }

        private func openPreferencesIfRequested() {
            guard preparation.showPreferences else { return }
            // Keep polling extension state while Safari handles the preferences request.
            SFSafariApplication.showPreferencesForExtension(
                withIdentifier: Identifiers.safariExtensionBundle, completionHandler: nil
            )
        }

        private func query() {
            queryInFlight = true
            Task { @MainActor [weak self] in
                let enabled: Bool?
                let errorDomain: String?
                let errorCode: Int?
                do {
                    let state = try await SFSafariExtensionManager.stateOfSafariExtension(withIdentifier: Identifiers.safariExtensionBundle)
                    enabled = state.isEnabled
                    errorDomain = nil
                    errorCode = nil
                } catch {
                    let error = error as NSError
                    enabled = nil
                    errorDomain = String(error.domain.prefix(128))
                    errorCode = error.code
                }
                guard let self else { return }
                queryInFlight = false
                guard isActive else { return }
                fixtures.event("safariExtensionState", metadata: [
                    "enabled": enabled.map { $0 as Any } ?? NSNull(),
                    "errorDomain": errorDomain.map { $0 as Any } ?? NSNull(),
                    "errorCode": errorCode.map { $0 as Any } ?? NSNull(),
                    "preparationNonce": preparation.nonce
                ],
                    operation: .init(requestID: nil, scenarioID: nil, iteration: nil))
            }
        }
    }

    static func prepareSafariVMExtension(_ preparation: SafariVMFixtures.ActivationPreparation) -> Task<Void, Never> {
        let probe = SafariVMActivationPreparationProbe(preparation)
        return Task { @MainActor in await probe.run() }
    }

    private func recordSafariVMExtensionState() {
        guard CurrentApp.isDockApp, !Self.didRequestSafariVMExtensionState else { return }
        Self.didRequestSafariVMExtensionState = true
        let fixtures = SafariVMFixtures.shared
        let operation = fixtures.capture()
        Task { @MainActor in
            do {
                let state = try await SFSafariExtensionManager.stateOfSafariExtension(withIdentifier: Identifiers.safariExtensionBundle)
                fixtures.event("safariExtensionState", metadata: [
                    "enabled": state.isEnabled,
                    "errorDomain": NSNull(),
                    "errorCode": NSNull()
                ], operation: operation)
            } catch {
                let error = error as NSError
                fixtures.event("safariExtensionState", metadata: [
                    "enabled": NSNull(),
                    "errorDomain": String(error.domain.prefix(128)),
                    "errorCode": error.code
                ], operation: operation)
            }
        }
    }
#endif

    init(
        approvalInbox: ApprovalInbox<ActiveApproval> = .init(),
        credentialDependencies: StartupCredentialCoordinator.Dependencies,
        walletList: WalletListServices, approvalServices: ApprovalServices,
        makeApprovalCoordinator: @escaping @MainActor (RequestHandle, NativeDeliveryNonce) -> NativeApprovalCoordinator
    ) {
        self.approvalInbox = approvalInbox
        self.credentialDependencies = credentialDependencies
        self.access = credentialDependencies.access
        self.walletList = walletList
        self.approvalServices = approvalServices
        self.makeApprovalCoordinator = makeApprovalCoordinator
        super.init()
        access.addObserver(self)
    }

    isolated deinit { access.removeObserver(self) }

    private var requiresExplicitUnlock: Bool {
        access.isLocked && access.hasLocked
    }
    
    func start(
        openOnLaunch: Bool,
        runtimeIdentity: AmbientRuntimeIdentity? = nil
    ) {
        if let runtimeIdentity,
           let owner = runtimeIdentity.nativeDeliveryOwner {
            nativeDeliveryOwner = owner
            isReady = true
        } else if CurrentApp.isDockApp {
            isReady = true
        }
        if openOnLaunch {
            pendingWalletOpenIntent.record()
        }
        resumePendingWork()
    }

    func process(route: NativeAgentRoute) {
        access.validateCurrentAccess()
        start(openOnLaunch: false)
        for coordinator in approvalInbox.coordinators { coordinator.expireIfDormant() }
        for coordinator in approvalInbox.dormantCoordinators { coordinator.retryRecovery() }
        switch route {
        case .approval(_, let handle, let nativeDeliveryNonce),
             .toolbarApproval(_, let handle, let nativeDeliveryNonce):
            if case .toolbarApproval = route, requiresExplicitUnlock { open() }
            let key = ApprovalRouteKey(
                handle: handle,
                nativeDeliveryNonce: nativeDeliveryNonce
            )
            if let existing = approvalInbox.coordinator(for: key) {
                guard !requiresExplicitUnlock else { return }
                if existing.isAwaitingAuthentication {
                    resumePendingWork()
                } else {
                    reactivateApprovalIfNeeded(for: key)
                }
                return
            }
            let coordinator = makeApprovalCoordinator(handle, nativeDeliveryNonce)
            guard approvalInbox.register(coordinator) else { return }
            restoreOldestRecoverableApproval()
            coordinator.onEvent = { [weak self, weak coordinator] event in
                guard let self, let coordinator,
                      self.approvalInbox.coordinator(for: key) === coordinator else {
                    return
                }
                switch event {
                case .authenticationRequired:
                    self.handleReceiptOwnedApproval(key)
                case .presentationChanged:
                    if !self.access.validateCurrentAccess() || self.approvalInbox.active(for: key)?.isRetired == true {
                        if coordinator.currentPresentation?.presentation.isTerminal == true {
                            self.removeApproval(key)
                        } else if self.approvalInbox.active(for: key)?.isRetired == true {
                            coordinator.reject()
                        }
                        return
                    }
                    if self.approvalInbox.active(for: key) == nil {
                        if coordinator.currentPresentation?.presentation.isTerminal == true {
                            self.removeApproval(key)
                        }
                        return
                    }
                    self.renderCurrentPresentation(for: handle, coordinator: coordinator)
                }
            }
            startPendingApprovals()
        case .showWallet:
            open()
        }
    }

    func open() {
        access.validateCurrentAccess()
        start(openOnLaunch: false)
        for coordinator in approvalInbox.coordinators { coordinator.expireIfDormant() }
        for coordinator in approvalInbox.dormantCoordinators { coordinator.retryRecovery() }
        restoreOldestRecoverableApproval()
        pendingWalletOpenIntent.record()
        if access.hasLocked, !access.validateCurrentAccess() {
            showLockedWallet()
            return
        }
        resumePendingWork()
    }

    private func resumePendingWork() {
        guard isReady else { return }
        access.validateCurrentAccess()
        startPendingApprovals()
        guard needsStartupAccess else {
            startupCredentials.dismissUnneededAuthentication()
            return
        }
        guard !access.hasLocked || access.validateCurrentAccess() else { return }
        startupCredentials.requestAccess(openWallet: pendingWalletOpenIntent.isPending)
    }

    private func startPendingApprovals() {
        guard isReady,
              let nativeDeliveryOwner else { return }
        for coordinator in approvalInbox.coordinators {
            coordinator.start(
                nativeDeliveryOwner: nativeDeliveryOwner
            )
            if requiresExplicitUnlock { coordinator.reject() }
        }
    }

    private func handleReceiptOwnedApproval(_ key: ApprovalRouteKey) {
        access.validateCurrentAccess()
        guard let coordinator = approvalInbox.coordinator(for: key),
              coordinator.canResumeAuthentication else { return }
        if requiresExplicitUnlock {
            coordinator.reject()
            return
        }
        resumePendingWork()
    }

    private func activateAwaitingApprovals() -> Bool {
        guard access.validateCurrentAccess(), let authorization = startupCredentials.accessSession else { return false }
        for key in approvalInbox.awaitingAuthenticationKeys {
            activateApproval(key, authorization: authorization)
        }
        guard access.validateCurrentAccess() else { return false }
        if hasLiveApprovalAwaitingAccess {
            startupCredentials.showUnavailable(openWallet: pendingWalletOpenIntent.isPending)
            return false
        }
        return true
    }

    private func cancelPendingApprovals() {
        for coordinator in approvalInbox.coordinators {
            coordinator.cancelBeforeAuthentication()
        }
    }

    private func removeApproval(_ key: ApprovalRouteKey) {
        approvalInbox.remove(key)
        startupCredentials.dismissUnneededAuthentication()
    }

    func applicationDidBecomeActive() {
        access.validateCurrentAccess()
        startupCredentials.refresh()
    }

    func walletAccessDidLock() {
        pendingWalletOpenIntent.cancel()
        let coordinators = approvalInbox.coordinators
        for coordinator in coordinators {
            let key = ApprovalRouteKey(handle: coordinator.handle, nativeDeliveryNonce: coordinator.nativeDeliveryNonce)
            if let controller = approvalInbox.active(for: key)?.detachForWalletLock(),
               let window = controller.window, Window.isVisibleContentWindow(window) {
                lockedApprovalWindows.append(controller)
            }
            coordinator.reject()
        }
    }

    private func reusableWalletWindow() -> WalletWindowController? {
        if let walletWindowController, walletWindowController.window.map(Window.isVisibleContentWindow) == true {
            return walletWindowController
        }
        lockedApprovalWindows.removeAll { $0.window.map(Window.isVisibleContentWindow) != true }
        return lockedApprovalWindows.last
    }

    private func showLockedWallet() {
        if let existing = reusableWalletWindow() {
            Window.reactivateWindow(existing)
            return
        }
        let controller = Window.showNew(closeOthers: false, activates: false)
        walletWindowController = controller
        controller.bindAccess(access) { [weak self] in self?.unlockWallet() }
        Window.reactivateWindow(controller)
    }

    private func unlockWallet(from controller: WalletWindowController? = nil) {
        guard !access.validateCurrentAccess() else { return }
        if let index = lockedApprovalWindows.firstIndex(where: { $0 === controller }) {
            lockedApprovalWindows.swapAt(index, lockedApprovalWindows.count - 1)
        }
        if !hasLiveApprovalAwaitingAccess { pendingWalletOpenIntent.record() }
        startupCredentials.requestAccess()
    }

    private func closeLockedWindows() {
        let controllers = lockedApprovalWindows
        lockedApprovalWindows.removeAll()
        for controller in controllers { controller.close() }
        if walletWindowController?.contentViewController is WalletLockedViewController {
            walletWindowController?.close()
            walletWindowController = nil
        }
    }

    private func showWallet() {
        guard access.validateCurrentAccess() else { return }
        if let walletWindowController = reusableWalletWindow() {
            self.walletWindowController = walletWindowController
            lockedApprovalWindows.removeAll { $0 === walletWindowController }
            let didInstall = { [weak self, weak walletWindowController] in
                guard let self, let walletWindowController,
                      self.walletWindowController === walletWindowController,
                      access.validateCurrentAccess() else { return }
                Window.reactivateWindow(walletWindowController)
                let extras = lockedApprovalWindows
                lockedApprovalWindows.removeAll()
                extras.forEach { $0.close() }
            }
            if walletWindowController.contentViewController is WalletLockedViewController {
                let accounts = AccountsListViewController(access: NativeWalletAccess(access), services: walletList)
                walletWindowController.installProtectedContent(accounts, access: accounts.walletAccess, didInstall: didInstall)
            } else {
                didInstall()
            }
            return
        }
        let accountsList = AccountsListViewController(access: NativeWalletAccess(access), services: walletList)
        let windowController = Window.showNew(closeOthers: CurrentApp.isDockApp, activates: false)
        windowController.bindAccess(access) { [weak self] in self?.unlockWallet() }
        walletWindowController = windowController
        windowController.installProtectedContent(accountsList, access: accountsList.walletAccess) { [weak self, weak windowController] in
            guard let self, let windowController, walletWindowController === windowController,
                  access.validateCurrentAccess() else { return }
            Window.reactivateWindow(windowController)
        }
    }

    private func activateApproval(_ key: ApprovalRouteKey, authorization: WalletAccessSession) {
        guard let coordinator = approvalInbox.coordinator(for: key),
              coordinator.isAwaitingAuthentication else { return }
        if approvalInbox.active(for: key) == nil {
            let approval = ActiveApproval(coordinator: coordinator, access: access, services: approvalServices, unlock: { [weak self] in self?.unlockWallet(from: $0) })
            guard approvalInbox.activate(approval, for: key) else { return }
        }
        coordinator.resumeAfterAuthentication(authorization: authorization)
    }

    func renderCurrentPresentation(
        for handle: RequestHandle,
        coordinator: NativeApprovalCoordinator,
        allowNewWaitingWindow: Bool = false
    ) {
        guard let approval = activeApproval(for: handle, coordinator: coordinator) else { return }
        guard access.validateCurrentAccess(), !approval.isRetired else {
            if coordinator.currentPresentation?.presentation.isTerminal == true {
                removeApproval(ApprovalRouteKey(handle: handle, nativeDeliveryNonce: coordinator.nativeDeliveryNonce))
            } else {
                coordinator.reject()
            }
            return
        }
        guard let snapshot = approval.beginRenderingCurrentPresentation(
                  allowNewWaitingWindow: allowNewWaitingWindow
              ) else { return }
        let preserveFocus = coordinator.expiredWhileWaiting &&
            (!NSApp.isActive || approval.windowController?.window?.isKeyWindow != true)
        let finishedWindowAction = approval.present(snapshot.presentation)
        guard access.validateCurrentAccess(), !approval.isRetired || finishedWindowAction != nil else { return }
        if finishedWindowAction != nil {
            removeApproval(ApprovalRouteKey(
                handle: handle,
                nativeDeliveryNonce: coordinator.nativeDeliveryNonce
            ))
        }
        if preserveFocus { return }
        if case .rejecting = snapshot.presentation { return }
        if !activateOldestPresentedApproval(), finishedWindowAction == .closeAndActivate {
            Window.activateBrowser(specific: .safari)
        }
    }

    private func reactivateApprovalIfNeeded(for key: ApprovalRouteKey) {
        approvalInbox.active(for: key)?.restorePresentation(retryPaused: true, using: self)
    }

    @discardableResult
    private func activateOldestPresentedApproval() -> Bool {
        guard access.validateCurrentAccess() else { return false }
        guard let oldest = approvalInbox.oldestActive(where: { approval in
            guard !approval.coordinator.isFinished,
                  let window = approval.windowController?.window else {
                return false
            }
            return Window.isVisibleContentWindow(window)
        }) else { return false }
        oldest.value.activate()
        return true
    }

    private func activeApproval(
        for handle: RequestHandle,
        coordinator: NativeApprovalCoordinator
    ) -> ActiveApproval? {
        let key = ApprovalRouteKey(
            handle: handle,
            nativeDeliveryNonce: coordinator.nativeDeliveryNonce
        )
        guard let approval = approvalInbox.active(for: key),
              approval.coordinator === coordinator else { return nil }
        return approval
    }

    func restoreOldestRecoverableApproval() {
        guard access.validateCurrentAccess() else { return }
        guard let oldest = approvalInbox.oldestActive(where: {
            $0.coordinator.canReactivate && ($0.coordinator.isPaused || $0.isDismissed)
        }) else { return }
        oldest.value.restorePresentation(retryPaused: false, using: self)
    }


}

extension Agent.ActiveApproval {

    fileprivate func present(
        _ presentation: NativeApprovalCoordinator.Presentation
    ) -> Agent.FinishedApprovalWindowAction? {
        switch presentation {
        case .approval(let review):
            present(review)
        case .waiting:
            showWaiting()
        case .retryRequired(let message) where message == .preflightExpired || message == .nonceConflict:
            showFailureSurface(retry: true, reason: Strings.sendTransaction, detail: services.messages[message])
        case .retryRequired(let message):
            showFailureSurface(retry: true, reason: services.messages[message])
        case .rejecting:
            showFailureSurface()
        case .interrupted:
            if isDismissed { return close() }
            showFailureSurface(reason: Strings.approvalInterrupted, revealWindow: false)
            retire()
            return Agent.FinishedApprovalWindowAction.none
        case .finished, .superseded:
            return close()
        }
        return nil
    }

    private func present(_ review: NativeApprovalReview) {
        guard review.isActive,
              let windowController = approvalWindow(peer: review.request.peerMeta) else { return }
        switch review.action {
        case .selectAccount(let action):
            presentAccountSelection(action, mode: .selectAccount, review: review)
        case .switchAccount(let action):
            presentAccountSelection(action, mode: .switchAccount, review: review)
        case .approveMessage(let action):
            showApproveMessage(action, review: review)
        case .approveTransaction(let action):
            let controller = ApproveTransactionViewController(
                action: action,
                review: review,
                access: walletAccess,
                names: services.names,
                services: services.transactions,
                authenticate: { [authenticate] in await authenticate($0, .sendTransaction, $1, $2) }
            ) { [weak self] approval in
                guard let self, validateActions(for: review) else {
                    approval?.authorization.invalidate()
                    return
                }
                if let approval {
                    coordinator.approveTransaction(
                        approval.transaction,
                        review: review,
                        authorization: approval.authorization
                    )
                } else {
                    coordinator.reject(review: review)
                }
            }
            installProtectedContent(controller, in: windowController)
        case .addEthereumChain(let action):
            presentAddEthereumChain(action, review: review)
        }
    }

    private func approvalWindow(peer: PeerMeta? = nil) -> WalletWindowController? {
        guard walletAccess.validateCurrentAccess(), !isRetired else { return nil }
        if let windowController {
            if let peer {
                windowController.approvalPeer = peer
            }
            return windowController
        }
        let controller = Window.showNew(
            closeOthers: false,
            approvalPeer: peer ?? coordinator.peer,
            activates: false
        )
        windowController = controller
        guard walletAccess.validateCurrentAccess(), !isRetired else { return nil }
        return controller
    }

    private func installProtectedContent(
        _ content: NSViewController, in controller: WalletWindowController,
        revealWindow: Bool = true, didInstall: @escaping () -> Void = {}
    ) {
        controller.installProtectedContent(content, access: walletAccess) { [weak self, weak controller] in
            guard let self, let controller, walletAccess.validateCurrentAccess(), !isRetired else { return }
            if revealWindow, let window = controller.window, !Window.isVisibleContentWindow(window) {
                controller.showWindow(nil)
            }
            didInstall()
        }
    }

    private func presentAddEthereumChain(
        _ action: AddEthereumChainAction,
        review: NativeApprovalReview
    ) {
        guard let controller = approvalWindow(), validateActions(for: review) else { return }
        installWaitingSurface(reason: Strings.loading, in: controller, didInstall: { [weak self, weak controller] in
            guard let self, let controller, validateActions(for: review) else { return }
            guard let window = controller.window else {
                coordinator.reject(review: review)
                return
            }
            let alert = NSAlert()
            alert.messageText = Strings.addNetwork
            alert.informativeText = Self.chainApprovalDescription(action.chainToAdd, origin: review.request.configurationKey)
            alert.alertStyle = .informational
            alert.addButton(withTitle: Strings.ok).setAccessibilityIdentifier("safari.approval.approve")
            alert.addButton(withTitle: Strings.cancel).setAccessibilityIdentifier("safari.approval.reject")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, validateActions(for: review) else { return }
                if response == .alertFirstButtonReturn {
                    guard walletAccess.beginAction() else { return }
                    coordinator.approveAddEthereumChain(review: review)
                } else {
                    coordinator.reject(review: review)
                }
            }
        })
    }

    static func chainApprovalDescription(_ network: EthereumNetworkFromDapp, origin: String) -> String {
        [origin, ApprovalTextSanitizer.inline(network.chainName),
         "\(Strings.chainID): \(network.chainId)",
         "\(Strings.currencySymbol): \(ApprovalTextSanitizer.currencySymbol(network.nativeCurrency.symbol))",
         "\(Strings.currencyDecimals): \(network.nativeCurrency.decimals)",
         "\(Strings.rpc): \(network.defaultRpcUrl)"].joined(separator: "\n\n")
    }

    private func presentAccountSelection(
        _ action: SelectAccountAction,
        mode: NativeAccountSelectionMode,
        review: NativeApprovalReview
    ) {
        let session = NativeAccountSelectionSession(action: action, mode: mode, review: review) {
            [weak self] accounts, network in
            guard let self, validateActions(for: review) else { return }
            guard let accounts else {
                coordinator.reject(review: review)
                return
            }
            let ethereumNetwork = accounts.contains {
                $0.account.coin == .ethereum
            } ? network : nil
            coordinator.approveAccounts(accounts, ethereumNetwork: ethereumNetwork, review: review)
        }
        let controller = NativeAccountSelectionViewController(accountSelection: session, access: walletAccess,
            walletsManager: services.wallets, names: services.names, networks: services.networks)
        guard let window = approvalWindow() else { return }
        installProtectedContent(controller, in: window)
    }

    private func showApproveMessage(
        _ action: SignMessageAction,
        review: NativeApprovalReview
    ) {
        guard let controller = approvalWindow() else { return }
        let window = controller.window
        var authenticationTask: Task<Void, Never>?
        let authenticate = authenticate
        let approveViewController = ApproveViewController(
            subject: action.subject,
            meta: action.meta,
            account: action.account,
            walletId: action.walletId,
            solanaClusterOptions: action.solanaClusterOptions,
            review: review,
            access: walletAccess,
            names: services.names
        ) { [weak self, weak window] source, decision in
            guard let self, validateActions(for: review), window?.contentViewController === source else { return }
            guard case .approved(let cluster) = decision else {
                coordinator.reject(review: review)
                return
            }
            guard authenticationTask == nil, let window,
                  let challenge = review.makeMessageAuthenticationChallenge(solanaCluster: cluster) else {
                coordinator.reject(review: review)
                return
            }
            authenticationTask = Task { [weak self, weak window, weak source] in
                defer { challenge.invalidate() }
                guard self?.validateActions(for: review) == true, !Task.isCancelled else { return }
                let result = await authenticate(window, action.subject.asAuthenticationReason, challenge, review)
                guard let self, let window, let source, !Task.isCancelled,
                      validateActions(for: review), window.contentViewController === source else {
                    result.grant?.invalidate()
                    return
                }
                authenticationTask = nil
                if let authorization = result.grant {
                    coordinator.approveMessage(solanaCluster: cluster, review: review, authorization: authorization)
                    (window.contentViewController as? ApproveViewController)?.enableWaiting()
                } else if !source.resumeReview(after: result) {
                    coordinator.reject(review: review)
                }
            }
        }
        approveViewController.localWindowCloseCompletion = {
            authenticationTask?.cancel()
            authenticationTask = nil
        }
        installProtectedContent(approveViewController, in: controller)
    }

    private func showWaiting() {
        guard let controller = approvalWindow() else { return }
        installWaitingSurface(reason: Strings.loading, in: controller)
    }

    private func showFailureSurface(retry: Bool = false, reason: String = Strings.somethingWentWrong,
                                    detail: String? = nil, revealWindow: Bool = true) {
        guard let controller = approvalWindow() else { return }
        installWaitingSurface(
            reason: reason,
            detail: detail,
            in: controller,
            isWorking: false,
            revealWindow: revealWindow,
            retryAction: retry ? { [weak self] in
                guard let self, !isRetired, walletAccess.beginAction() else { return }
                coordinator.retryRecovery()
            } : nil
        )
    }

    private func installWaitingSurface(
        reason: String,
        detail: String? = nil,
        in windowController: WalletWindowController,
        isWorking: Bool = true,
        revealWindow: Bool = true,
        retryAction: (() -> Void)? = nil,
        didInstall: @escaping () -> Void = {}
    ) {
        guard walletAccess.validateCurrentAccess(), !isRetired else { return }
        let outgoing = windowController.contentViewController
        if !(outgoing is WaitingViewController) {
            windowController.window?.delegate = nil
        }
        Self.dismissApprovalSheets(in: windowController.window)
        guard walletAccess.validateCurrentAccess(), !isRetired else { return }
        if let waiting = outgoing as? WaitingViewController {
            waiting.update(reason: reason, detail: detail, isWorking: isWorking, retryAction: retryAction)
            installProtectedContent(waiting, in: windowController, revealWindow: revealWindow, didInstall: didInstall)
            return
        }
        let waiting = WaitingViewController(
            reason: reason,
            detail: detail,
            isWorking: isWorking,
            retryAction: retryAction
        ) {
            Window.activateBrowser(specific: .safari)
        }
        installProtectedContent(waiting, in: windowController, revealWindow: revealWindow, didInstall: didInstall)
    }

    @discardableResult
    private func close() -> Agent.FinishedApprovalWindowAction {
        guard !isRetired else { return .none }
        let window = windowController?.window
        let action = Self.finishedApprovalWindowAction(
            windowNumber: window?.windowNumber,
            isVisible: window?.isVisible == true,
            isMiniaturized: window?.isMiniaturized == true
        )
        retire()
        window?.delegate = nil
        Self.dismissApprovalSheets(in: window)
        if action != .none {
            Window.closeWindow(idToClose: window?.windowNumber)
        }
        return action
    }

    static func finishedApprovalWindowAction(
        windowNumber: Int?,
        isVisible: Bool,
        isMiniaturized: Bool
    ) -> Agent.FinishedApprovalWindowAction {
        guard windowNumber != nil else { return .none }
        return isVisible || isMiniaturized ? .closeAndActivate : .close
    }

    fileprivate func restorePresentation(retryPaused: Bool, using agent: Agent) {
        guard walletAccess.validateCurrentAccess(), !isRetired, coordinator.canReactivate else { return }
        guard restorePresentation() else { return }
        if coordinator.isPaused && retryPaused && !coordinator.requiresExplicitReviewRetry {
            coordinator.retryRecovery()
        }
        agent.renderCurrentPresentation(
            for: coordinator.handle,
            coordinator: coordinator,
            allowNewWaitingWindow: true
        )
        activate()
    }

    private static func dismissApprovalSheets(in window: NSWindow?) {
        guard let window else { return }
        for sheet in window.sheets {
            dismissApprovalSheets(in: sheet)
            window.endSheet(sheet, returnCode: .abort)
            sheet.orderOut(nil)
        }
    }
}

@MainActor
enum DockAppLauncher {

    static func openDockApp() async -> Bool {
        guard let dockAppURL, !Task.isCancelled else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.allowsRunningApplicationSubstitution = false
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: dockAppURL, configuration: configuration) { application, error in
                continuation.resume(returning: application != nil && error == nil)
            }
        }
    }

    private static var dockAppURL: URL? {
        guard Bundle.main.bundleIdentifier == Identifiers.macOSAmbientBundle
        else { return nil }

        guard let url = enclosingAppURL(
                  forHelperAt: Bundle.main.bundleURL
              ),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    static func enclosingAppURL(forHelperAt helperURL: URL) -> URL? {
        guard helperURL.isFileURL else { return nil }
        let helperURL = helperURL.standardizedFileURL
        guard helperURL.lastPathComponent == "Big Wallet.app" else {
            return nil
        }
        let helpersURL = helperURL.deletingLastPathComponent()
        let extensionContentsURL = helpersURL.deletingLastPathComponent()
        let extensionURL = extensionContentsURL.deletingLastPathComponent()
        let pluginsURL = extensionURL.deletingLastPathComponent()
        let appContentsURL = pluginsURL.deletingLastPathComponent()
        let appURL = appContentsURL.deletingLastPathComponent()
        guard helpersURL.lastPathComponent == "Helpers",
              extensionContentsURL.lastPathComponent == "Contents",
              extensionURL.pathExtension == "appex",
              pluginsURL.lastPathComponent == "PlugIns",
              appContentsURL.lastPathComponent == "Contents",
              appURL.pathExtension == "app" else { return nil }
        return appURL
    }
}

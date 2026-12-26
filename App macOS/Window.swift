import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

@MainActor
struct NativeWalletAccess {
    let controller: WalletAccessController
    let generation: UInt64

    init(_ controller: WalletAccessController) {
        self.controller = controller
        generation = controller.generation
    }

    @discardableResult
    func validateCurrentAccess() -> Bool {
        return controller.validateCurrentAccess(expectedGeneration: generation)
    }

    var hasCurrentPresentation: Bool {
        return controller.matchesPresentation(generation)
    }

    func beginAction() -> Bool {
        controller.recordInteraction(expectedGeneration: generation)
    }

    func requireCurrentAccess() throws -> WalletAccessSession {
        return try controller.requireCurrentAccess(expectedGeneration: generation)
    }
}

@MainActor
protocol NativeWindowContentRetirement: AnyObject {
    func retire()
}

@MainActor
protocol NativeWalletProtectedContent: NativeWindowContentRetirement {
    var walletAccess: NativeWalletAccess { get }
}

final class WalletWindowController: NSWindowController, WalletAccessObserver {
    var approvalPeer: PeerMeta?
    let walletEdits = WalletWindowEdits()
    private(set) var currentAuthenticationSession: WindowAuthenticationSession?
    private(set) var walletAccess: WalletAccessController?
    private var unlock: (() -> Void)?
    private struct LockedPresentation {
        let generation: UInt64
        let controller: WalletLockedViewController
    }
    private struct ContentInstallation {
        let controller: NSViewController
        let isCurrent: () -> Bool
        let didInstall: () -> Void
    }
    private var lockedPresentation: LockedPresentation?
    private var lockWindowCloseObserver: NativeApprovalWindowCloseObserver?
    private var pendingContent: ContentInstallation?
    private var preparingContent: NSViewController?
    private var isInstallingContent = false
    private enum State { case active, closing, closed }
    private var state = State.active
    fileprivate var cascadesOnFirstPresentation = false

    override func showWindow(_ sender: Any?) {
        let cascade = cascadesOnFirstPresentation
        cascadesOnFirstPresentation = false
        super.showWindow(sender)
        if cascade { Window.cascade(self) }
    }

    func bindAccess(_ access: WalletAccessController?, unlock: @escaping () -> Void) {
        self.unlock = unlock
        if walletAccess !== access {
            walletEdits.cancelAll()
            walletAccess?.removeObserver(self)
            walletAccess = access
            lockedPresentation = nil
            access?.addObserver(self)
        }
        if let window {
            lockWindowCloseObserver?.disable()
            let observer = NativeApprovalWindowCloseObserver { [weak self] in
                guard let self else { return }
                guard state == .active else { return }
                state = .closing
                defer { state = .closed }
                let pending = pendingContent
                pendingContent = nil
                lockedPresentation = nil
                walletEdits.cancelAll()
                currentAuthenticationSession?.cancel()
                if let current = contentViewController as? any NativeWalletProtectedContent,
                   let controller = contentViewController {
                    conceal(controller)
                    if controller !== preparingContent {
                        contentViewController = nil
                        current.retire()
                    }
                }
                conceal(preparingContent)
                Window.clearText(in: preparingContent?.viewIfLoaded)
                if let pending { discard(pending.controller) }
            }
            lockWindowCloseObserver = observer
            observer.observe(window)
        }
        reconcileLockedPresentation()
    }

    func walletAccessDidLock() {
        walletEdits.cancelAll()
        reconcileLockedPresentation()
    }

    func reconcileLockedPresentation() {
        guard state == .active, let access = walletAccess, access.isLocked, access.hasLocked else { return }
        let generation = access.generation
        if let presentation = lockedPresentation, presentation.generation == generation,
           contentViewController === presentation.controller || pendingContent?.controller === presentation.controller { return }
        let locked = WalletLockedViewController { [weak self, weak access] locked in
            guard let self, let access, walletAccess === access,
                  access.isLocked, lockedPresentation?.controller === locked,
                  contentViewController === locked else { return }
            unlock?()
        }
        lockedPresentation = LockedPresentation(generation: generation, controller: locked)
        enqueueContent(ContentInstallation(controller: locked, isCurrent: { [weak self, weak access] in
            guard let self, let access else { return false }
            return walletAccess === access && access.isLocked && access.generation == generation
        }, didInstall: {}), revokingAccess: true)
    }

    @discardableResult
    func prepareToReopen(access: NativeWalletAccess) -> Bool {
        guard state != .closing, walletAccess === access.controller, access.validateCurrentAccess() else { return false }
        state = .active
        return true
    }

    func installProtectedContent(
        _ next: NSViewController, access: NativeWalletAccess, didInstall: @escaping () -> Void = {}
    ) {
        installContent(next, while: { self.walletAccess === access.controller && access.validateCurrentAccess() }, didInstall: didInstall)
    }

    func installContent(
        _ next: NSViewController, while isCurrent: @escaping () -> Bool, didInstall: @escaping () -> Void = {}
    ) {
        enqueueContent(ContentInstallation(controller: next, isCurrent: isCurrent, didInstall: didInstall))
    }

    private func enqueueContent(_ installation: ContentInstallation, revokingAccess: Bool = false) {
        let startsTransition = !isInstallingContent
        isInstallingContent = true
        let superseded = pendingContent
        pendingContent = installation
        if revokingAccess { concealProtectedContent() }
        if let superseded, superseded.controller !== installation.controller { discard(superseded.controller) }
        guard startsTransition else { return }
        defer { isInstallingContent = false }
        while let installation = pendingContent {
            pendingContent = nil
            install(installation)
        }
    }

    private func accepts(_ installation: ContentInstallation) -> Bool {
        let valid = state == .active && installation.isCurrent()
        return valid && state == .active && pendingContent == nil
    }

    private func install(_ installation: ContentInstallation) {
        let next = installation.controller
        guard accepts(installation) else { reject(next); return }
        preparingContent = next
        defer { preparingContent = nil }
        let nextView = next.view
        nextView.isHidden = true
        nextView.setAccessibilityHidden(true)
        guard accepts(installation) else { reject(next); return }
        if contentViewController !== next {
            let previous = contentViewController
            conceal(previous)
            contentViewController = nil
            currentAuthenticationSession?.cancel()
            (previous as? any NativeWindowContentRetirement)?.retire()
        }
        guard accepts(installation) else { reject(next); return }
        if lockedPresentation?.controller !== next { lockedPresentation = nil }
        contentViewController = next
        guard accepts(installation) else { reject(next); return }
        nextView.setAccessibilityHidden(false)
        nextView.isHidden = false
        guard accepts(installation) else { reject(next); return }
        preparingContent = nil
        installation.didInstall()
    }

    private func concealProtectedContent() {
        let current = contentViewController
        conceal(current)
        Window.clearText(in: current?.viewIfLoaded)
        if preparingContent !== current {
            conceal(preparingContent)
            Window.clearText(in: preparingContent?.viewIfLoaded)
        }
        currentAuthenticationSession?.cancel()
        Window.dismissSheets(in: window)
        if let modal = NSApp.modalWindow, modal !== window, modal.sheetParent == nil {
            Window.clearText(in: modal.contentView)
            NSApp.abortModal()
            modal.orderOut(nil)
        }
        window?.delegate = nil
        approvalPeer = nil
    }

    private func conceal(_ controller: NSViewController?) {
        controller?.viewIfLoaded?.isHidden = true
        controller?.viewIfLoaded?.setAccessibilityHidden(true)
    }

    private func reject(_ controller: NSViewController) {
        discard(controller)
        if pendingContent == nil { reconcileLockedPresentation() }
    }

    private func discard(_ controller: NSViewController) {
        conceal(controller)
        if contentViewController === controller { contentViewController = nil }
        if preparingContent === controller { preparingContent = nil }
        (controller as? any NativeWindowContentRetirement)?.retire()
        controller.viewIfLoaded?.removeFromSuperview()
    }

    isolated deinit {
        walletEdits.cancelAll()
        walletAccess?.removeObserver(self)
        currentAuthenticationSession?.cancel()
        lockWindowCloseObserver?.disable()
    }

    func authenticate(
        reason: AuthenticationReason,
        challenge: WalletAuthenticationChallenge,
        review: NativeApprovalReview? = nil,
        dependencies: WindowAuthenticationSession.Dependencies = .init()
    ) async -> WalletAuthenticationResult {
        guard currentAuthenticationSession == nil, !Task.isCancelled,
              review?.isActive != false,
              let walletAccess, walletAccess.validateCurrentAccess(),
              let window, Window.isVisibleContentWindow(window) else {
            challenge.invalidate()
            return .interactionUnavailable
        }
        let session = WindowAuthenticationSession(
            owner: window, reason: reason, challenge: challenge, review: review,
            access: NativeWalletAccess(walletAccess), dependencies: dependencies
        )
        currentAuthenticationSession = session
        defer {
            if currentAuthenticationSession === session { currentAuthenticationSession = nil }
        }
        return await session.run()
    }
}

@MainActor
final class WalletLockedViewController: NSViewController {
    private let unlock: (WalletLockedViewController) -> Void

    init(unlock: @escaping (WalletLockedViewController) -> Void) {
        self.unlock = unlock
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func loadView() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 400))
        let title = NSTextField(labelWithString: Strings.walletLocked)
        title.font = .systemFont(ofSize: 22, weight: .medium)
        title.alignment = .center
        let button = NSButton(title: Strings.unlock, target: self, action: #selector(unlockWallet))
        button.bezelStyle = .rounded
        button.setAccessibilityIdentifier("wallet.unlock")
        let stack = NSStackView(views: [title, button])
        stack.orientation = .vertical
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])
        self.view = view
    }

    @objc func unlockWallet() { unlock(self) }
}

@MainActor
final class MacWalletAccessLifecycle: NSObject {
    private let access: WalletAccessController
    private let protectedDataAvailable: @MainActor () -> Bool
    private var observations = [(NotificationCenter, NSObjectProtocol)]()
    private var inputMonitor: Any?

    init(
        access: WalletAccessController,
        containingAppURL: URL? = nil,
        applicationNotifications: NotificationCenter = .default,
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        protectedDataAvailable: @escaping @MainActor () -> Bool = { NSApp.isProtectedDataAvailable },
        monitorsInput: Bool = true
    ) {
        self.access = access
        self.protectedDataAvailable = protectedDataAvailable
        super.init()
        access.isProtectedDataAvailable = protectedDataAvailable
        observe(Notification.Name.NSApplicationProtectedDataWillBecomeUnavailable, in: applicationNotifications) { [weak self] in
            self?.access.lock(reason: .protectedDataUnavailable)
        }
        observe(NSApplication.didBecomeActiveNotification, in: applicationNotifications) { [weak self] in self?.checkActivation() }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observe(name, in: workspaceNotifications) { [weak self] in self?.access.lock(reason: .systemSleep) }
        }
        observe(NSWorkspace.sessionDidResignActiveNotification, in: workspaceNotifications) { [weak self] in
            self?.access.lock(reason: .sessionInactive)
        }
        if let containingAppURL {
            let path = containingAppURL.resolvingSymlinksInPath().standardizedFileURL.path
            let token = workspaceNotifications.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == Identifiers.macOSAppBundle,
                      app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == path else { return }
                MainActor.assumeIsolated { self?.access.lock(reason: .containingAppTerminated) }
            }
            observations.append((workspaceNotifications, token))
        }
        if monitorsInput { installInputMonitor() }
        checkActivation()
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter, action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        observations.append((center, token))
    }

    private func installInputMonitor() {
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .magnify, .rotate, .swipe
        ]) { [weak self] event in
            guard let self else { return event }
            let wasUnlocked = !self.access.isLocked
            if [.scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .magnify, .rotate, .swipe].contains(event.type) ||
                event.type == .keyDown && event.isARepeat {
                self.access.recordContinuousInteraction()
                return self.access.isLocked && wasUnlocked ? nil : event
            }
            return !self.access.recordInteraction() && wasUnlocked ? nil : event
        }
    }

    func checkActivation() {
        if !protectedDataAvailable() { access.lock(reason: .protectedDataUnavailable) }
        else { access.validateCurrentAccess() }
    }

    isolated deinit {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        for (center, token) in observations { center.removeObserver(token) }
    }
}

@MainActor
struct Window {
    
    private static var isClosingAllWindows = false

    static func dismissSheets(in window: NSWindow?) {
        guard let window else { return }
        for sheet in window.sheets {
            dismissSheets(in: sheet)
            clearText(in: sheet.contentView)
            window.endSheet(sheet, returnCode: .abort)
            sheet.orderOut(nil)
        }
    }

    static func clearText(in view: NSView?) {
        guard let view else { return }
        if let field = view as? NSTextField {
            field.stringValue = ""
            field.toolTip = nil
        }
        if let text = view as? NSTextView { text.string = "" }
        view.subviews.forEach { clearText(in: $0) }
    }

    static func clearSecretInput(_ field: NSTextField?) {
        guard let field else { return }
        if let editor = field.currentEditor() {
            (editor as? NSTextView)?.breakUndoCoalescing()
            editor.string = ""
            _ = field.abortEditing()
        }
        field.stringValue = ""
    }

    static func authenticate(
        in window: NSWindow?,
        reason: AuthenticationReason,
        challenge: WalletAuthenticationChallenge,
        review: NativeApprovalReview? = nil
    ) async -> WalletAuthenticationResult {
        guard let controller = window?.windowController as? WalletWindowController else {
            challenge.invalidate()
            return .interactionUnavailable
        }
        return await controller.authenticate(reason: reason, challenge: challenge, review: review)
    }
    
    static func showNew(
        closeOthers: Bool,
        approvalPeer: PeerMeta? = nil,
        activates: Bool = true
    ) -> WalletWindowController {
        if closeOthers {
            closeAll()
        }
        
        let windowController = new
        windowController.approvalPeer = approvalPeer
        windowController.cascadesOnFirstPresentation = !closeOthers
        if activates { activate(windowController) }

        return windowController
    }

    fileprivate static func cascade(_ windowController: WalletWindowController) {
        if let frame = windowController.window?.frame {
            let stepX: CGFloat = 18
            let stepY: CGFloat = 16

            let topLeft = CGPoint(x: frame.minX, y: frame.maxY)
            var validCascadeIndexes = [Int]()

            let validateActiveSpace = windowController.window?.isOnActiveSpace == true
            for otherWindow in NSApplication.shared.windows where
                otherWindow !== windowController.window &&
                isVisibleContentWindow(otherWindow) {
                if validateActiveSpace, !otherWindow.isOnActiveSpace { continue }
                let otherTopLeft = CGPoint(x: otherWindow.frame.minX, y: otherWindow.frame.maxY)

                let deltaX = otherTopLeft.x - topLeft.x
                let deltaY = otherTopLeft.y - topLeft.y

                if deltaX.truncatingRemainder(dividingBy: stepX).isZero, deltaY.truncatingRemainder(dividingBy: stepY).isZero {
                    let xIndex = deltaX / stepX
                    let yIndex = deltaY / stepY
                    if xIndex == yIndex {
                        validCascadeIndexes.append(Int(xIndex))
                    }
                }
            }

            if let previousCascadeIndex = validCascadeIndexes.max() {
                let cascadeIndex = CGFloat(previousCascadeIndex + 1)
                let newTopLeft = CGPoint(x: topLeft.x + stepX * cascadeIndex, y: topLeft.y + stepY * cascadeIndex)
                windowController.window?.setFrameTopLeftPoint(newTopLeft)
            }
        }
    }

    static private func activate(_ windowController: NSWindowController) {
        windowController.showWindow(nil)
        activateWindow(windowController.window)
    }
    
    static func activateWindow(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    
    static func reactivateWindow(_ windowController: NSWindowController) {
        windowController.showWindow(nil)
        if windowController.window?.isMiniaturized == true {
            windowController.window?.deminiaturize(nil)
        }
        activateWindow(windowController.window)
    }

    static func isVisibleContentWindow(_ window: NSWindow) -> Bool {
        window.contentViewController != nil &&
            (window.isVisible || window.isMiniaturized)
    }

    static func closeWindow(idToClose: Int?) {
        guard !isClosingAllWindows else { return }
        if let id = idToClose, let windowToClose = NSApplication.shared.windows.first(where: { $0.windowNumber == id }) {
            windowToClose.close()
        }
    }
    
    private static func closeAll() {
        isClosingAllWindows = true
        NSApplication.shared.windows.filter(isVisibleContentWindow).forEach { window in
            window.close()
        }
        isClosingAllWindows = false
    }
    
    static func activateBrowser(specific browser: Browser?) {
        if let browser = browser, browser != .unknown {
            activateBrowser(browser)
            return
        }
        
        let browsers = NSWorkspace.shared.runningApplications.filter { app in
            if let bundleId = app.bundleIdentifier {
                return Browser.allBundleIds.contains(bundleId)
            } else {
                return false
            }
        }
        
        guard !browsers.isEmpty else { return }
        
        let browsersPids = Set(browsers.map { $0.processIdentifier })
        let options = CGWindowListOption(arrayLiteral: [.excludeDesktopElements, .optionOnScreenOnly])
        guard let windows = CGWindowListCopyWindowInfo(options, CGWindowID(0)) as? [[String: AnyObject]] else { return }
        for window in windows {
            if let pid = window[kCGWindowOwnerPID as String] as? pid_t, browsersPids.contains(pid) {
                browsers.first(where: { $0.processIdentifier == pid })?.activate()
                return
            }
        }
    }
    
    private static func activateBrowser(_ browser: Browser) {
        NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == browser.rawValue })?.activate()
    }
    
    private static var new: WalletWindowController {
        return NSStoryboard.main.instantiateController(
            withIdentifier: "initial"
        ) as! WalletWindowController
    }
    
}

@MainActor
extension NSStoryboard {
    static let main = NSStoryboard(name: "Main", bundle: nil)
}

@MainActor
func instantiate<ViewController: NSViewController>(_ type: ViewController.Type) -> ViewController {
    return NSStoryboard.main.instantiateController(withIdentifier: String(describing: type)) as! ViewController
}

@MainActor
func instantiate<ViewController: NSViewController>(
    _ type: ViewController.Type, creator: @escaping (NSCoder) -> ViewController?
) -> ViewController {
    NSStoryboard.main.instantiateController(identifier: String(describing: type), creator: creator)
}

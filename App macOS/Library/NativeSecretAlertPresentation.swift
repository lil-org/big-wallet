import WalletDomain
import WalletAuthority
import WalletNetworking
import Cocoa

@MainActor
final class NativeSecretAlertPresentation {
    typealias Token = SecretPresentationSession.Token
    typealias Authentication = @MainActor () async throws -> WalletAuthenticationGrant?
    typealias Export = @MainActor (WalletAuthenticationGrant) async throws -> WalletExportedSecret

    private enum Phase {
        case waitingForSecret, authenticating, exporting, showing
    }

    private enum Authorization {
        case authenticate(Authentication)
        case grant(WalletAuthenticationGrant?)

        func invalidate() {
            if case .grant(let grant) = self { grant?.invalidate() }
        }
    }

    @MainActor
    private final class Reveal {
        let token: Token
        weak var window: NSWindow?
        let title: String
        var phase = Phase.waitingForSecret
        var canExport: () -> Bool = { true }
        var initialBackup = false
        var task: Task<Void, Never>?
        var sheet: Sheet?
        private var onEnd: (() -> Void)?

        init(token: Token, window: NSWindow, title: String, onEnd: @escaping () -> Void) {
            self.token = token
            self.window = window
            self.title = title
            self.onEnd = onEnd
        }

        func finish() {
            let completion = onEnd
            onEnd = nil
            completion?()
        }
    }

    @MainActor
    private final class Sheet: NSObject {
        let alert = NSAlert()
        let secretField = NSTextField(wrappingLabelWithString: "")
        private let finish: (Sheet, NSApplication.ModalResponse) -> Void

        init(title: String, finish: @escaping (Sheet, NSApplication.ModalResponse) -> Void) {
            self.finish = finish
            super.init()
            alert.messageText = title
            alert.alertStyle = .informational
            secretField.isSelectable = false
            secretField.isEditable = false
            secretField.preferredMaxLayoutWidth = 320
            alert.accessoryView = secretField
            alert.addButton(withTitle: Strings.ok)
            let copyButton = alert.addButton(withTitle: Strings.copy)
            copyButton.target = self
            copyButton.action = #selector(copyButtonClicked(_:))
        }

        func present(for window: NSWindow) {
            secretField.frame = NSRect(x: 0, y: 0, width: 320, height: secretField.fittingSize.height)
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                finish(self, response)
            }
        }

        @objc private func copyButtonClicked(_ sender: NSButton) {
            sender.isEnabled = false
            finish(self, .alertSecondButtonReturn)
        }

        func dismiss() {
            secretField.stringValue = ""
            alert.informativeText = ""
            if let window = alert.window.sheetParent {
                window.endSheet(alert.window, returnCode: .abort)
            }
            alert.window.orderOut(nil)
        }
    }

    private let session: SecretPresentationSession
    private var active: Reveal?
    private let validateSource: (NSWindow) -> Bool
    private let beginCopy: () -> Bool
    private let pasteboardChangeCount: () -> Int
    private let copy: (String) -> Bool
    private let notifications: NotificationCenter
    private let applicationIsActive: () -> Bool
    private let keyWindow: () -> NSWindow?
    private var observers = [NSObjectProtocol]()

    var isActive: Bool { active != nil }
    var isFinishingFailedValidation: Bool { session.isFinishingFailedValidation }
    var alert: NSAlert? { active?.sheet?.alert }

    init(
        validateSource: @escaping (NSWindow) -> Bool,
        validateExport: @escaping @MainActor (WalletExportedSecret) async throws -> Bool,
        beginCopy: @escaping () -> Bool = { true },
        pasteboardChangeCount: @escaping () -> Int = { NSPasteboard.general.changeCount },
        copy: @escaping (String) -> Bool = { SecretClipboard.shared.copy($0) },
        notifications: NotificationCenter = .default,
        applicationIsActive: @escaping () -> Bool = { NSApp.isActive },
        keyWindow: @escaping () -> NSWindow? = { NSApp.keyWindow }
    ) {
        self.validateSource = validateSource
        session = SecretPresentationSession(validateExport: validateExport)
        self.beginCopy = beginCopy
        self.pasteboardChangeCount = pasteboardChangeCount
        self.copy = copy
        self.notifications = notifications
        self.applicationIsActive = applicationIsActive
        self.keyWindow = keyWindow
        for name in [NSApplication.willResignActiveNotification, NSApplication.willHideNotification,
                     NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification,
                     NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let name = notification.name
                let window = notification.object as? NSWindow
                MainActor.assumeIsolated { self?.receive(name, window: window) }
            })
        }
    }

    isolated deinit {
        observers.forEach(notifications.removeObserver)
        invalidate()
    }

    static func acceptsKeyWindow(_ keyWindow: NSWindow?, owner: NSWindow, sheetWindow: NSWindow? = nil) -> Bool {
        guard let keyWindow, keyWindow.isKeyWindow else { return false }
        return keyWindow === owner || keyWindow === sheetWindow
    }

    func begin(in window: NSWindow, title: String, onEnd: @escaping () -> Void = {}) -> Token? {
        invalidate()
        let reveal = Reveal(token: session.begin(), window: window, title: title, onEnd: onEnd)
        active = reveal
        guard validatePresentation(reveal) else {
            invalidate(ifCurrent: reveal.token)
            return nil
        }
        return reveal.token
    }

    func authenticateAndReveal(for token: Token, canExport: @escaping () -> Bool = { true },
                               authenticate: @escaping Authentication, export: @escaping Export) {
        start(for: token, authorization: .authenticate(authenticate), canExport: canExport, export: export)
    }

    func reveal(for token: Token, authorization: WalletAuthenticationGrant?, canExport: @escaping () -> Bool = { true },
                export: @escaping Export) {
        start(for: token, authorization: .grant(authorization), canExport: canExport, export: export)
    }

    private func start(for token: Token, authorization: Authorization, canExport: @escaping () -> Bool, export: @escaping Export) {
        guard let reveal = active, reveal.token == token, reveal.phase == .waitingForSecret else {
            authorization.invalidate()
            return
        }
        guard validatePresentation(reveal) else {
            authorization.invalidate()
            invalidate(ifCurrent: token)
            return
        }
        reveal.canExport = canExport
        switch authorization {
        case .authenticate: reveal.phase = .authenticating
        case .grant(let grant):
            reveal.initialBackup = true
            guard grant != nil else { reportFailure(for: token); return }
            reveal.phase = .exporting
        }
        let initialBackup = reveal.initialBackup
        reveal.task = Task { [weak self] in
            do {
                let grant: WalletAuthenticationGrant?
                switch authorization {
                case .authenticate(let authenticate):
                    guard !Task.isCancelled, self?.isCurrent(token) == true else { return }
                    grant = try await authenticate()
                case .grant(let authorization):
                    grant = authorization
                }
                guard let grant else {
                    self?.invalidate(ifCurrent: token)
                    return
                }
                defer { grant.invalidate() }
                guard !Task.isCancelled, self?.beginExport(for: token) == true else {
                    self?.invalidate(ifCurrent: token)
                    return
                }
                let secret = try await withTaskCancellationHandler {
                    try await export(grant)
                } onCancel: {
                    grant.invalidate()
                }
                guard !Task.isCancelled, self?.show(secret, for: token) == true else {
                    secret.invalidate()
                    self?.invalidate(ifCurrent: token)
                    return
                }
            } catch WalletsManager.Error.keychainAccessFailure where initialBackup {
                self?.reportFailure(for: token)
            } catch where isUnreadableWalletBackup(error) {
                self?.reportFailure(for: token)
            } catch {
                self?.invalidate(ifCurrent: token)
            }
        }
    }

    private func reportFailure(for token: Token, copying: Bool = false) {
        guard !Task.isCancelled, let reveal = active, reveal.token == token, reveal.canExport(),
              let window = reveal.window, validatePresentation(reveal) else { invalidate(ifCurrent: token); return }
        invalidate(ifCurrent: token)
        showFailure(in: window, copying: copying, initialBackup: reveal.initialBackup)
    }

    private func showFailure(in window: NSWindow, copying: Bool, initialBackup: Bool) {
        let alert = NSAlert()
        alert.messageText = copying ? Strings.copyFailed : Strings.walletBackupFailed
        if initialBackup && !copying {
            alert.informativeText = String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords)
        }
        alert.addButton(withTitle: Strings.ok)
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    private func isCurrent(_ token: Token) -> Bool {
        active?.token == token && session.isCurrent(token)
    }

    private func validatePresentation(_ reveal: Reveal) -> Bool {
        guard active === reveal, let window = reveal.window else { return false }
        let eligible = validateSource(window) && applicationIsActive() && window.isVisible && !window.isMiniaturized &&
            Self.acceptsKeyWindow(keyWindow(), owner: window, sheetWindow: reveal.sheet?.alert.window)
        return eligible && active === reveal && session.isCurrent(reveal.token)
    }

    private func beginExport(for token: Token) -> Bool {
        guard let reveal = active, reveal.token == token else { return false }
        reveal.phase = .exporting
        return validatePresentation(reveal)
    }

    private func show(_ secret: WalletExportedSecret, for token: Token) -> Bool {
        guard let reveal = active, reveal.token == token, reveal.phase == .exporting,
              validatePresentation(reveal),
              session.store(secret, for: token) else { return false }
        session.validate(token) { [weak self, weak reveal] outcome in
            guard let self, let export = handleValidation(outcome, for: token) else { return }
            guard let reveal, validatePresentation(reveal), let window = reveal.window else {
                invalidate(ifCurrent: token)
                return
            }
            present(export, for: reveal, in: window)
        }
        return true
    }

    private func present(_ secret: WalletExportedSecret, for reveal: Reveal, in window: NSWindow) {
        let token = reveal.token
        let sheet = Sheet(title: reveal.title) { [weak self] sheet, response in
            self?.finish(response, for: token, sheet: sheet)
        }
        guard secret.withText({ sheet.secretField.stringValue = $0 }) else { invalidate(ifCurrent: token); return }
        reveal.phase = .showing
        reveal.task = nil
        reveal.sheet = sheet
        sheet.present(for: window)
    }

    private func finish(_ response: NSApplication.ModalResponse, for token: Token, sheet: Sheet) {
        guard let reveal = active, reveal.token == token, reveal.sheet === sheet else { return }
        guard response == .alertSecondButtonReturn else { invalidate(ifCurrent: token); return }
        session.validateCopy(token, changeCount: pasteboardChangeCount, begin: {
            sheet.secretField.stringValue = ""
            return validatePresentation(reveal) && beginCopy()
        }) { [weak self, weak reveal] outcome, changeCount in
            guard let self, let export = handleValidation(outcome, for: token, copying: true) else { return }
            guard let reveal, let window = reveal.window, validatePresentation(reveal) else { invalidate(ifCurrent: token); return }
            var copied = false
            guard export.withText({ text in
                invalidate(ifCurrent: token)
                guard validateSource(window), active == nil else { return }
                copied = pasteboardChangeCount() == changeCount && copy(text)
            }) else { reportFailure(for: token, copying: true); return }
            if !copied, active == nil, validateSource(window), applicationIsActive(), window.isVisible, !window.isMiniaturized {
                showFailure(in: window, copying: true, initialBackup: reveal.initialBackup)
            }
        }
    }

    private func handleValidation(_ outcome: SecretPresentationSession.ValidationOutcome, for token: Token,
                                  copying: Bool = false) -> WalletExportedSecret? {
        switch outcome {
        case .valid(let secret): return secret
        case .stale: invalidate(ifCurrent: token)
        case .unreadable: reportFailure(for: token, copying: copying)
        }
        return nil
    }

    func invalidate(ifCurrent token: Token? = nil) {
        guard token == nil || active?.token == token else { return }
        let previous = active
        active = nil
        session.invalidate()
        previous?.task?.cancel()
        previous?.sheet?.dismiss()
        previous?.finish()
    }

    @discardableResult
    func cancelAuthentication() -> Task<Void, Never>? {
        guard let active, active.phase == .authenticating else { return nil }
        let task = active.task
        invalidate()
        return task
    }

    func sourceDidChange() {
        active?.sheet?.secretField.stringValue = ""
        session.sourceDidChange { [weak self] token, outcome in
            guard let self, let export = handleValidation(outcome, for: token) else { return }
            guard let reveal = active, reveal.token == token else { return }
            guard validatePresentation(reveal), let sheet = reveal.sheet,
                  export.withText({ sheet.secretField.stringValue = $0 }) else { invalidate(ifCurrent: token); return }
        }
    }

    func sourceWillDisappear() {
        if active?.phase != .authenticating { invalidate() }
    }

    private func receive(_ name: Notification.Name, window: NSWindow?) {
        guard let reveal = active else { return }
        switch name {
        case NSApplication.willResignActiveNotification, NSApplication.willHideNotification:
            sourceWillDisappear()
        case NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification:
            if let window, window === reveal.window || window === reveal.sheet?.alert.window { invalidate() }
        case NSWindow.didResignKeyNotification:
            guard reveal.phase != .authenticating, let window,
                  window === reveal.window || window === reveal.sheet?.alert.window else { return }
            let token = reveal.token
            Task { [weak self] in
                await Task.yield()
                guard let self, let current = active, current.token == token, !validatePresentation(current) else { return }
                invalidate(ifCurrent: token)
            }
        case NSWindow.didBecomeKeyNotification:
            if reveal.phase != .authenticating, let window,
               window !== reveal.window, window !== reveal.sheet?.alert.window { invalidate() }
        default:
            break
        }
    }
}

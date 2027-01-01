import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

@MainActor
final class StartupCredentialCoordinator: NSObject, WalletAccessObserver {
    enum Event: Equatable {
        case authenticated, cancelled, setupRequiredInDockApp, handedOff, unlockRequested
    }

    @MainActor
    struct Dependencies {
        typealias Biometrics = @MainActor (String, WalletAuthenticationChallenge) async throws -> WalletAuthenticationResult?

        let credentials: WalletCredentials
        let canCreatePassword: Bool
        let attemptBiometrics: Biometrics
        let openDock: @MainActor () async -> Bool
        let access: WalletAccessController

        init(access: WalletAccessController) {
            self.init(credentials: access.credentials, access: access)
        }

        init(credentials: WalletCredentials, canCreatePassword: Bool = CurrentApp.canCreatePassword,
             attemptBiometrics: Biometrics? = nil, openDock: @escaping @MainActor () async -> Bool = DockAppLauncher.openDockApp,
             access: WalletAccessController? = nil) {
            self.credentials = credentials
            self.canCreatePassword = canCreatePassword
            self.attemptBiometrics = attemptBiometrics ?? { reason, challenge in
                guard credentials.canUseBiometrics else { return nil }
                return try await credentials.attemptBiometricsCheckingCredential(reason: reason, challenge: challenge)
            }
            self.openDock = openDock
            self.access = access ?? WalletAccessController(credentials: credentials)
        }
    }

    private enum State {
        case idle, welcome, creating, repeating(String), authenticating
        case enteringPassword, saving, unavailable, handingOff, handoffFailed, authenticated, locked
    }

    private let dependencies: Dependencies
    private let access: WalletAccessController
    private let needsAccess: @MainActor () -> Bool
    private let onEvent: (Event) -> Void
    private var state = State.idle
    private var presentationGeneration: UInt64 = 0
    private var handoffTask: Task<Void, Never>?
    private var authenticationAttempt: WalletAccessController.AuthenticationAttempt?
    var accessSession: WalletAccessSession? { access.session }
    private var closeObserver: NativeApprovalWindowCloseObserver?
    private(set) var windowController: WalletWindowController?

    init(dependencies: Dependencies, needsAccess: @escaping @MainActor () -> Bool = { true },
         onEvent: @escaping (Event) -> Void) {
        self.dependencies = dependencies
        access = dependencies.access
        self.needsAccess = needsAccess
        self.onEvent = onEvent
        super.init()
        access.addObserver(self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(walletsChanged), name: .walletsChanged, object: nil
        )
    }

    isolated deinit {
        handoffTask?.cancel()
        access.removeObserver(self)
        authenticationAttempt?.cancel()
        closeObserver?.disable()
        retirePresentation()
        NotificationCenter.default.removeObserver(self)
    }

    func requestAccess(openWallet: Bool = false) {
        if access.validateCurrentAccess() {
            let valid = (try? access.requireCurrentAccess()) != nil
            guard openWallet || needsAccess() else {
                dismissUnneededAuthentication()
                return
            }
            if valid {
                transition(to: .authenticated)
                closeWindow()
                onEvent(.authenticated)
                return
            }
            if !access.isLocked {
                showUnavailable(openWallet: openWallet)
                if let windowController { Window.reactivateWindow(windowController) }
                return
            }
            if openWallet { onEvent(.unlockRequested) }
        }
        if authenticationAttempt?.isCurrent != true { beginAccessAuthentication() }
        guard authenticationAttempt?.isCurrent == true else { return }
        if case .locked = state { transition(to: .idle) }
        switch state {
        case .unavailable, .handoffFailed, .saving: break
        default: reconcile()
        }
        if let windowController { Window.reactivateWindow(windowController) }
    }

    func refresh() {
        switch state {
        case .idle, .authenticated, .unavailable, .handoffFailed, .saving, .locked: return
        default: reconcile()
        }
    }

    func cancel() {
        switch state {
        case .idle, .authenticated: return
        case .locked:
            closeWindow()
            return
        default: break
        }
        transition(to: .idle)
        cancelAccessAuthentication()
        closeWindow()
        onEvent(.cancelled)
    }

    func walletAccessDidLock() {
        let previous = authenticationAttempt
        authenticationAttempt = nil
        previous?.cancel()
        transition(to: .locked, retiringPresentation: false)
    }

    private func unlock() {
        guard access.isLocked else { return }
        onEvent(.unlockRequested)
        requestAccess()
    }

    private func beginAccessAuthentication() {
        let attempt = access.beginAuthentication(canComplete: needsAccess) { [weak self] cancelled in
            guard let self, authenticationAttempt === cancelled else { return }
            authenticationAttempt = nil
            transition(to: .locked)
        }
        if attempt.isCurrent { authenticationAttempt = attempt }
    }

    private func cancelAccessAuthentication() {
        let pending = authenticationAttempt
        authenticationAttempt = nil
        pending?.cancel()
    }

    @objc private func walletsChanged() {
        refresh()
    }

    private func reconcile() {
        guard !dismissUnneededAuthentication() else { return }
        do {
            let passwordState = try dependencies.credentials.passwordState()
            guard !dismissUnneededAuthentication() else { return }
            switch passwordState {
            case .missing:
                if dependencies.canCreatePassword {
                    switch state {
                    case .welcome, .creating, .repeating: break
                    default: showWelcome()
                    }
                } else {
                    beginDockHandoff()
                }
            case .present:
                switch state {
                case .authenticated:
                    if access.validateCurrentAccess() {
                        onEvent(.authenticated)
                    } else {
                        beginAuthentication()
                    }
                case .authenticating, .enteringPassword:
                    break
                default:
                    beginAuthentication()
                }
            }
        } catch {
            if !dismissUnneededAuthentication() { showUnavailable() }
        }
    }

    @discardableResult
    private func transition(to state: State, retiringPresentation: Bool = true) -> UInt64 {
        presentationGeneration &+= 1
        let generation = presentationGeneration
        self.state = state
        let previousTask = handoffTask
        handoffTask = nil
        authenticationAttempt?.cancelOperation()
        previousTask?.cancel()
        guard presentationGeneration == generation else { return generation }
        if retiringPresentation { retirePresentation() }
        return generation
    }

    private func accepts(_ generation: UInt64) -> Bool {
        presentationGeneration == generation && authenticationAttempt.map(\.isCurrent) != false
    }

    private func retirePresentation() {
        (windowController?.contentViewController as? any NativeWindowContentRetirement)?.retire()
    }

    private func present(_ controller: NSViewController, generation: UInt64) {
        guard accepts(generation) else { return }
        if windowController == nil {
            let created = Window.showNew(closeOthers: false, activates: false)
            guard accepts(generation) else {
                created.close()
                return
            }
            windowController = created
            created.bindAccess(access) { [weak self] in self?.unlock() }
            if let window = created.window {
                let observer = NativeApprovalWindowCloseObserver { [weak self] in self?.cancel() }
                closeObserver = observer
                observer.observe(window)
            }
        }
        guard let windowController, accepts(generation) else { return }
        windowController.window?.delegate = nil
        windowController.installContent(controller, while: { [weak self] in self?.accepts(generation) == true }) {
            [weak self, weak windowController] in
            guard self?.accepts(generation) == true, let windowController else { return }
            Window.reactivateWindow(windowController)
        }
    }

    private func closeWindow() {
        closeObserver?.disable()
        closeObserver = nil
        let controller = windowController
        windowController = nil
        controller?.window?.delegate = nil
        controller?.close()
    }

    private func showWelcome() {
        let generation = transition(to: .welcome)
        let controller = WelcomeViewController { [weak self] in
            guard let self, accepts(generation) else { return }
            reconcile()
            guard accepts(generation) else { return }
            showPassword(mode: .create)
        }
        present(controller, generation: generation)
    }

    private func showPassword(mode: PasswordStep, draft: String? = nil) {
        let state: State = switch mode {
        case .create: .creating
        case .repeatAfterCreate: .repeating(draft ?? "")
        case .enter: .enteringPassword
        }
        let generation = transition(to: state)
        let controller = PasswordViewController(
            configuration: .init(mode: mode, reason: .start),
            beginAction: { [weak self] in self?.accepts(generation) == true }
        ) { [weak self] action in
            guard let self, accepts(generation) else { return }
            handle(action, generation: generation)
        }
        present(controller, generation: generation)
    }

    private func handle(_ action: PasswordViewController.Action, generation: UInt64) {
        switch action {
        case .retry:
            break
        case .cancel:
            switch state {
            case .creating: showWelcome()
            case .repeating: showPassword(mode: .create)
            case .enteringPassword: cancel()
            default: break
            }
        case .submit(let password):
            reconcile()
            guard accepts(generation) else { return }
            switch state {
            case .creating:
                guard password.isOkAsPassword else { return }
                showPassword(mode: .repeatAfterCreate, draft: password)
            case .repeating(let draft):
                guard password == draft, password.isOkAsPassword else { return }
                savePassword(password)
            case .enteringPassword:
                guard let attempt = authenticationAttempt, attempt.isCurrent else { return }
                let challenge = dependencies.credentials.makeWalletAccessChallenge()
                defer { challenge.invalidate() }
                let operation = attempt.replaceOperation(challenge: challenge)
                do {
                    if let grant = try dependencies.credentials.verify(password: password, challenge: challenge) {
                        completeAuthentication(grant, operation: operation)
                    } else if operation.isCurrent {
                        dismissUnneededAuthentication()
                    }
                } catch WalletCredentialError.authorizationUnavailable {
                    if operation.isCurrent, !dismissUnneededAuthentication() { cancel() }
                } catch {
                    if operation.isCurrent, !dismissUnneededAuthentication() { showUnavailable() }
                }
            default:
                break
            }
        }
    }

    private func beginAuthentication() {
        let generation = transition(to: .authenticating)
        guard let authenticationAttempt, authenticationAttempt.isCurrent else { return }
        let challenge = dependencies.credentials.makeWalletAccessChallenge()
        if windowController != nil {
            present(WaitingViewController(reason: Strings.loading), generation: generation)
        }
        guard accepts(generation) else { challenge.invalidate(); return }
        let attempt = dependencies.attemptBiometrics
        authenticationAttempt.replaceOperation(challenge: challenge) { [weak self] operation in
            guard self?.dismissUnneededAuthentication() == false else { return }
            let outcome: WalletAuthenticationResult?
            do { outcome = try await attempt(AuthenticationReason.start.title, challenge) }
            catch {
                guard let self, !Task.isCancelled, operation.isCurrent, accepts(generation),
                      !dismissUnneededAuthentication() else { return }
                showUnavailable()
                return
            }
            guard let self, !Task.isCancelled, operation.isCurrent, accepts(generation),
                  !dismissUnneededAuthentication() else {
                if case .granted(let grant)? = outcome { grant.invalidate() }
                return
            }
            defer { if case .granted(let grant)? = outcome { grant.invalidate() } }
            do {
                guard try dependencies.credentials.passwordState() == .present else {
                    reconcile()
                    return
                }
                guard operation.isCurrent, !dismissUnneededAuthentication() else { return }
                if case .granted(let grant)? = outcome { completeAuthentication(grant, operation: operation) }
                else { showPassword(mode: .enter) }
            } catch {
                if operation.isCurrent, !dismissUnneededAuthentication() { showUnavailable() }
            }
        }
    }

    private func completeAuthentication(_ grant: WalletAuthenticationGrant, operation: WalletAccessController.AuthenticationAttempt.Operation) {
        defer { grant.invalidate() }
        guard operation.isCurrent, !dismissUnneededAuthentication() else { return }
        let generation = presentationGeneration
        do {
            guard try dependencies.credentials.passwordState() == .present else {
                if operation.isCurrent { reconcile() }
                return
            }
        } catch {
            if operation.isCurrent, !dismissUnneededAuthentication() { showUnavailable() }
            return
        }
        guard operation.isCurrent, !dismissUnneededAuthentication() else { return }
        guard let attempt = authenticationAttempt else { return }
        do {
            guard let session = try dependencies.credentials.checkedAccessSession(authorization: grant) else {
                if operation.isCurrent, !dismissUnneededAuthentication() { cancel() }
                return
            }
            guard try operation.completeCheckingCredential(session) else {
                if authenticationAttempt === attempt, !dismissUnneededAuthentication() {
                    cancelAccessAuthentication()
                    access.lock(reason: .idle)
                }
                return
            }
        } catch {
            if operation.isCurrent, !dismissUnneededAuthentication() { showUnavailable() }
            return
        }
        guard presentationGeneration == generation, authenticationAttempt === attempt else {
            if authenticationAttempt === attempt { authenticationAttempt = nil }
            return
        }
        authenticationAttempt = nil
        transition(to: .authenticated)
        closeWindow()
        onEvent(.authenticated)
    }

    private func savePassword(_ password: String) {
        guard dependencies.canCreatePassword else { return }
        let controller = windowController?.contentViewController as? PasswordViewController
        let generation = transition(to: .saving)
        controller?.render(.init(mode: .repeatAfterCreate, availability: .saving))
        guard accepts(generation), let authenticationAttempt, authenticationAttempt.isCurrent else { return }
        let credentials = dependencies.credentials
        authenticationAttempt.replaceOperation { [weak self, credentials] operation in
            let result: Result<WalletPasswordCreationResult, Error>
            do { result = .success(try await credentials.createPasswordIfMissing(password)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled, operation.isCurrent, accepts(generation) else { return }
            switch result {
            case .success(.created):
                do {
                    let challenge = credentials.makeWalletAccessChallenge()
                    guard operation.attachChallenge(challenge) else { return }
                    guard let grant = try credentials.verify(password: password, challenge: challenge) else {
                        reconcile()
                        return
                    }
                    completeAuthentication(grant, operation: operation)
                } catch {
                    showUnavailable()
                }
            case .success(.alreadyExists): reconcile()
            case .failure: showUnavailable()
            }
        }
    }

    @discardableResult
    func dismissUnneededAuthentication() -> Bool {
        guard !needsAccess() else { return false }
        switch state {
        case .authenticating, .enteringPassword, .unavailable: break
        case .idle where authenticationAttempt != nil || windowController != nil: break
        default: return false
        }
        let generation = transition(to: .idle)
        guard generation == presentationGeneration else { return true }
        cancelAccessAuthentication()
        guard generation == presentationGeneration else { return true }
        closeWindow()
        return true
    }

    func showUnavailable(reason: String = Strings.failedToLoad, openWallet: Bool = false) {
        let failedHandoff = if case .handingOff = state { true } else { false }
        let generation = transition(to: failedHandoff ? .handoffFailed : .unavailable)
        let controller = WaitingViewController(
            reason: reason, isWorking: false,
            retryAction: { [weak self] in
                guard let self, accepts(generation), !dismissUnneededAuthentication() else { return }
                if failedHandoff && !needsAccess() {
                    beginDockHandoff()
                    return
                }
                transition(to: .idle)
                requestAccess(openWallet: openWallet)
            }
        )
        present(controller, generation: generation)
    }

    private func beginDockHandoff() {
        if case .handingOff = state {
            onEvent(.setupRequiredInDockApp)
            return
        }
        let generation = transition(to: .handingOff)
        onEvent(.setupRequiredInDockApp)
        guard accepts(generation) else { return }
        if windowController != nil {
            present(WaitingViewController(reason: Strings.loading), generation: generation)
        }
        let openDock = dependencies.openDock
        handoffTask = Task { [weak self] in
            let succeeded = await openDock()
            guard let self, !Task.isCancelled, accepts(generation) else { return }
            handoffTask = nil
            guard succeeded else {
                showUnavailable(reason: Strings.somethingWentWrong)
                return
            }
            transition(to: .idle)
            cancelAccessAuthentication()
            closeWindow()
            onEvent(.handedOff)
        }
    }
}

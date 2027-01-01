import WalletDomain
import WalletAuthority
import UIKit

class PasswordViewController: UIViewController, WalletAccessObserver {

    let access: WalletAccessController
    private var credentials: WalletCredentials { access.credentials }

    init(access: WalletAccessController) {
        self.access = access
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    var waitBeforeLocalAuthentication: @MainActor () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(100))
    }
    let presentation = PasswordPresentation()
    private var authenticationAttempt: WalletAccessController.AuthenticationAttempt?
    private var navigationTask: Task<Void, Never>?
    private var shouldDiscardCreationStack = false
    private var isVisible = false
    private var isRetired = false
    var passwordToRepeat: String?

    let passwordTextField = UITextField()

    private var viewDidAppear = false

    isolated deinit {
        authenticationAttempt?.cancel()
        navigationTask?.cancel()
        access.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        navigationTask?.cancel()
        navigationTask = nil
        isVisible = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        guard isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        if let transitionCoordinator,
           transitionCoordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
               if !context.isCancelled { self?.retirePasswordForm() }
           }) { return }
        retirePasswordForm()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { retirePasswordForm() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        access.addObserver(self)
        view.backgroundColor = .systemBackground
        navigationItem.backButtonDisplayMode = .minimal
        passwordTextField.prepareSecretDraftHistory()
        passwordTextField.delegate = self
        passwordTextField.placeholder = Strings.password
        passwordTextField.textAlignment = .center
        passwordTextField.borderStyle = .roundedRect
        passwordTextField.font = .preferredFont(forTextStyle: .title2)
        passwordTextField.adjustsFontForContentSizeCategory = true
        passwordTextField.isSecureTextEntry = true
        passwordTextField.textContentType = .oneTimeCode
        passwordTextField.autocorrectionType = .no
        passwordTextField.spellCheckingType = .no
        passwordTextField.smartDashesType = .no
        passwordTextField.smartQuotesType = .no
        passwordTextField.smartInsertDeleteType = .no
        passwordTextField.accessibilityIdentifier = "wallet.password"
        if passwordToRepeat != nil { presentation.step = .repeatAfterCreate }
        refreshPasswordState()
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationBecameActive),
            name: UIApplication.didBecomeActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationBecameActive), name: .walletsChanged, object: nil
        )

        presentation.showsLogo = presentation.step == .enter
#if os(iOS)
        if presentation.showsLogo { navigationController?.setNavigationBarHidden(true, animated: false) }
#endif
        hostWalletScreen {
            WalletPasswordScreen(presentation: presentation, field: passwordTextField,
                                 retry: { [weak self] in self?.refreshPasswordState() },
                                 submit: { [weak self] in self?.submit() })
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if viewDidAppear { refreshPasswordState() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        if !isRetired, presentation.isCreating {
            focusOnPasswordTextField()
        }
        discardCreationStackWhenVisible()
        if !viewDidAppear {
            viewDidAppear = true
            if presentation.step == .enter {
                askForLocalAuthentication()
            }
        }
    }

    @discardableResult
    private func refreshPasswordState() -> Bool {
        guard !presentation.isSaving, !isRetired else { return false }
        do {
            switch try credentials.passwordState() {
            case .present:
                if presentation.step != .enter {
                    shouldDiscardCreationStack = presentation.isCreating || shouldDiscardCreationStack
                    clearPasswordDrafts()
                    presentation.step = .enter
                    discardCreationStackWhenVisible()
                }
            case .missing:
                shouldDiscardCreationStack = false
                if !presentation.isCreating {
                    clearPasswordDrafts()
                    presentation.step = .create
                    navigationController?.setNavigationBarHidden(false, animated: false)
                    presentation.showsLogo = false
                }
            }
            passwordTextField.isEnabled = true
            presentation.canSubmit = true
            return true
        } catch {
            showPasswordUnavailable()
            return false
        }
    }

    private func clearPasswordDrafts() {
        passwordToRepeat = nil
        passwordTextField.clearSecretDraft()
    }

    private func discardCreationStackWhenVisible() {
        guard isVisible, shouldDiscardCreationStack else { return }
        navigationTask?.cancel()
        navigationTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, isVisible, presentation.step == .enter,
                  shouldDiscardCreationStack, let navigationController,
                  navigationController.topViewController === self else { return }
            shouldDiscardCreationStack = false
            navigationController.setViewControllers([self], animated: false)
        }
    }

    private func showPasswordUnavailable() {
        shouldDiscardCreationStack = presentation.isCreating || shouldDiscardCreationStack
        clearPasswordDrafts()
        presentation.step = nil
        passwordTextField.resignFirstResponder()
        passwordTextField.isEnabled = false
        presentation.canSubmit = false
        presentation.showsLogo = false
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    @objc private func applicationBecameActive() {
        guard viewIfLoaded?.window != nil, !presentation.isSaving, !isRetired else { return }
        refreshPasswordState()
    }

    private func askForLocalAuthentication() {
        guard !isRetired else { return }
        let attempt = beginAuthentication()
        attempt.replaceOperation { [weak self, credentials, waitBeforeLocalAuthentication] operation in
            defer {
                if operation.isCurrent { attempt.cancel() }
            }
            do { try await waitBeforeLocalAuthentication() } catch { return }
            guard self?.canStartAuthentication(operation) == true else { return }
            let challenge = credentials.makeWalletAccessChallenge()
            guard operation.attachChallenge(challenge) else { return }
            let grant = await LocalAuthentication.authorize(reason: Strings.enterWallet,
                presentPasswordAlertFrom: { nil }, passwordReason: nil, challenge: challenge, credentials: credentials)
            guard let self, !Task.isCancelled, !isRetired, operation.isCurrent,
                  viewIfLoaded?.window != nil else {
                grant?.invalidate()
                return
            }
            if let grant {
                guard refreshPasswordState(), presentation.step == .enter else { grant.invalidate(); return }
                finishAuthentication(grant, operation: operation)
            } else {
                cancelAuthentication(attempt)
                guard refreshPasswordState(), presentation.step == .enter else { return }
                didFailLocalAuthentication()
            }
        }
    }

    private func didFailLocalAuthentication() {
        navigationController?.setNavigationBarHidden(false, animated: false)
        presentation.showsLogo = false
        focusOnPasswordTextField()
    }

    private func focusOnPasswordTextField() {
        passwordTextField.becomeFirstResponder()
    }

    func submit() {
        guard !presentation.isSaving, !isRetired else { return }
        let previousMode = presentation.step
        guard refreshPasswordState(), presentation.step == previousMode else { return }
        switch presentation.step {
        case .create:
            if passwordTextField.text?.isOkAsPassword == true {
                let passwordViewController = PasswordViewController(access: access)
                passwordViewController.passwordToRepeat = passwordTextField.text
                clearPasswordDrafts()
                navigationController?.pushViewController(passwordViewController, animated: true)
            } else {
                showMessageAlert(text: Strings.typeAtLeast)
            }
        case .repeatAfterCreate:
            if let password = passwordTextField.text, !password.isEmpty, password == passwordToRepeat {
                clearPasswordDrafts()
                let attempt = beginAuthentication()
                guard attempt.isCurrent else { return }
                presentation.isSaving = true
                presentation.canSubmit = false
                navigationController?.view.isUserInteractionEnabled = false
                attempt.replaceOperation { [weak self, credentials] operation in
                    let result: Result<WalletPasswordCreationResult, Error>
                    do { result = .success(try await credentials.createPasswordIfMissing(password)) }
                    catch { result = .failure(error) }
                    guard let self, !Task.isCancelled, !isRetired, operation.isCurrent else { return }
                    presentation.isSaving = false
                    presentation.canSubmit = true
                    navigationController?.view.isUserInteractionEnabled = true
                    switch result {
                    case .success(.created):
                        let challenge = credentials.makeWalletAccessChallenge()
                        guard operation.attachChallenge(challenge) else { return }
                        if let grant = try? credentials.verify(password: password, challenge: challenge) {
                            finishAuthentication(grant, operation: operation)
                        } else {
                            cancelAuthentication(attempt)
                            showPasswordUnavailable()
                        }
                    case .success(.alreadyExists):
                        cancelAuthentication(attempt)
                        clearPasswordDrafts()
                        shouldDiscardCreationStack = true
                        presentation.step = nil
                        if !refreshPasswordState() || presentation.step != .enter { showPasswordUnavailable() }
                    case .failure:
                        cancelAuthentication(attempt)
                        showPasswordUnavailable()
                    }
                }
            } else {
                showMessageAlert(text: Strings.passwordDoesNotMatch)
            }
        case .enter:
            let password = passwordTextField.text ?? ""
            let attempt = beginAuthentication()
            guard attempt.isCurrent else { return }
            let challenge = credentials.makeWalletAccessChallenge()
            defer { challenge.invalidate() }
            let operation = attempt.replaceOperation(challenge: challenge)
            do {
                if let authorization = try credentials.verify(password: password, challenge: challenge) {
                    finishAuthentication(authorization, operation: operation)
                } else {
                    cancelAuthentication(attempt)
                    showMessageAlert(text: Strings.passwordDoesNotMatch)
                }
            } catch {
                cancelAuthentication(attempt)
                showPasswordUnavailable()
            }
        case nil:
            break
        }
    }

    private func beginAuthentication() -> WalletAccessController.AuthenticationAttempt {
        cancelAuthentication()
        let attempt = access.beginAuthentication { [weak self] cancelled in
            guard let self, authenticationAttempt === cancelled else { return }
            authenticationAttempt = nil
            authenticationWasCancelled()
        }
        if !isRetired, attempt.isCurrent { authenticationAttempt = attempt }
        else { attempt.cancel() }
        return attempt
    }

    private func canStartAuthentication(_ operation: WalletAccessController.AuthenticationAttempt.Operation) -> Bool {
        !isRetired && operation.isCurrent && isVisible && viewIfLoaded?.window != nil
    }

    private func finishAuthentication(_ grant: WalletAuthenticationGrant, operation: WalletAccessController.AuthenticationAttempt.Operation) {
        guard !isRetired, operation.isCurrent, let attempt = authenticationAttempt else { grant.invalidate(); return }
        clearPasswordDrafts()
        if operation.complete(grant) {
            if authenticationAttempt === attempt { authenticationAttempt = nil }
        } else {
            cancelAuthentication(attempt)
            if !isRetired, refreshPasswordState() { didFailLocalAuthentication() }
        }
    }

    private func authenticationWasCancelled() {
        clearPasswordDrafts()
        guard isViewLoaded, !isRetired else { return }
        presentation.isSaving = false
        if presentation.step == .repeatAfterCreate { presentation.step = .create }
        passwordTextField.isEnabled = !presentation.isUnavailable
        presentation.canSubmit = !presentation.isUnavailable
        navigationController?.view.isUserInteractionEnabled = true
        navigationController?.setNavigationBarHidden(false, animated: false)
        presentation.showsLogo = false
    }

    private func cancelAuthentication() {
        guard let attempt = authenticationAttempt else { return }
        cancelAuthentication(attempt)
    }

    private func cancelAuthentication(_ attempt: WalletAccessController.AuthenticationAttempt) {
        attempt.cancel()
        if authenticationAttempt === attempt { authenticationAttempt = nil }
    }

    func walletAccessDidLock() {
        retirePasswordForm()
    }

    private func retirePasswordForm() {
        guard !isRetired else { return }
        isRetired = true
        presentation.canSubmit = false
        cancelAuthentication()
        navigationTask?.cancel()
        navigationTask = nil
        clearPasswordDrafts()
        clearPresentedWalletInputs()
        dismissPresentedWalletContent()
        viewIfLoaded?.endEditing(true)
        viewIfLoaded?.isUserInteractionEnabled = false
    }

    func walletAccessDidUnlock() {
        retirePasswordForm()
    }

}

extension PasswordViewController: UITextFieldDelegate {

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        submit()
        return false
    }

}

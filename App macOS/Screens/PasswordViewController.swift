import AppKit
import WalletDomain

final class PasswordViewController: NSViewController, WalletSecretForm {
    enum Availability {
        case ready, saving, unavailable
    }

    enum Action {
        case submit(String), cancel, retry
    }

    struct Configuration {
        let mode: PasswordStep
        var reason: AuthenticationReason? = nil
        var availability: Availability = .ready
    }

    private var configuration: Configuration
    private var beginAction: (() -> Bool)?
    private var onAction: ((Action) -> Void)?
    let presentation = PasswordPresentation()
    let passwordTextField = NSSecureTextField()

    init(configuration: Configuration, beginAction: @escaping () -> Bool, onAction: @escaping (Action) -> Void) {
        self.configuration = configuration
        self.beginAction = beginAction
        self.onAction = onAction
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        passwordTextField.delegate = self
        passwordTextField.cell?.allowsUndo = false
        passwordTextField.alignment = .center
        passwordTextField.bezelStyle = .roundedBezel
        passwordTextField.placeholderString = Strings.password
        passwordTextField.setAccessibilityIdentifier("safari.authentication.password")
        applyConfiguration()
        hostWalletScreen {
            WalletPasswordScreen(presentation: presentation, field: passwordTextField,
                                 cancel: { [weak self] in self?.cancel() },
                                 submit: { [weak self] in self?.submit() })
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if passwordTextField.isEnabled {
            view.window?.makeFirstResponder(passwordTextField)
        }
    }

    func render(_ configuration: Configuration, clearInput: Bool = false) {
        let changedMode = self.configuration.mode != configuration.mode
        let recovered = self.configuration.availability == .unavailable && configuration.availability == .ready
        self.configuration = configuration
        guard isViewLoaded else { return }
        if changedMode || clearInput || configuration.availability != .ready {
            Window.clearSecretInput(passwordTextField)
        }
        applyConfiguration()
        if recovered, passwordTextField.isEnabled, view.window?.isKeyWindow == true {
            view.window?.makeFirstResponder(passwordTextField)
        }
    }

    func retire() {
        onAction = nil
        beginAction = nil
        clearSecretField()
        presentation.canSubmit = false
        presentation.canCancel = false
    }

    func clearSecretField() {
        Window.clearSecretInput(passwordTextField)
        passwordTextField.isEnabled = false
    }

    private func applyConfiguration() {
        if let reason = configuration.reason, reason != .start {
            presentation.reason = "\(Strings.to) " + reason.title.lowercased()
        } else {
            presentation.reason = ""
        }
        presentation.step = configuration.availability == .unavailable ? nil : configuration.mode
        presentation.isSaving = configuration.availability == .saving
        passwordTextField.isEnabled = onAction != nil && configuration.availability == .ready
        presentation.canCancel = onAction != nil && !presentation.isSaving
        updateSubmitButton()
    }

    private func updateSubmitButton() {
        guard onAction != nil else {
            presentation.canSubmit = false
            return
        }
        switch configuration.availability {
        case .unavailable:
            presentation.canSubmit = true
        case .saving:
            presentation.canSubmit = false
        case .ready:
            presentation.canSubmit = configuration.mode == .enter
                ? !passwordTextField.stringValue.isEmpty
                : passwordTextField.stringValue.isOkAsPassword
        }
    }

    func submit() {
        guard onAction != nil, beginAction?() == true, let onAction else { return }
        switch configuration.availability {
        case .unavailable: onAction(.retry)
        case .saving: break
        case .ready:
            updateSubmitButton()
            guard presentation.canSubmit else { return }
            onAction(.submit(passwordTextField.stringValue))
        }
    }

    func cancel() {
        guard onAction != nil, beginAction?() == true, configuration.availability != .saving else { return }
        onAction?(.cancel)
    }
}

extension PasswordViewController: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        handleEditingCommand(commandSelector, in: textView)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard onAction != nil, beginAction?() == true else { return }
        updateSubmitButton()
    }
}

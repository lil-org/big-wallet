import AppKit
import WalletDomain
import WalletAuthority

final class ImportViewController: WalletAccessViewController, NativeWalletProtectedContent, WalletDialog {
    @MainActor
    struct Dependencies {
        var validate = WalletImportState.validateInput
        var prepareStore = WalletImportState.prepareStore
        var importWallet = WalletImportState.importWallet
        var runPasswordPrompt: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    }

    var dependencies = Dependencies()
    private(set) lazy var importState = WalletImportState(
        readInput: { [weak self] in self?.textField.stringValue },
        validateAccess: { [weak self] in self?.validateManagementActions() == true },
        requireAccess: { [walletAccess] in try walletAccess.requireCurrentAccess() },
        onEvent: { [weak self] in self?.handleImport($0) }
    )
    let textField = NSTextField()
    private var isRetired: Bool { importState.phase == .retired }
    private var passwordPrompt: NSAlert?
    private var hasCurrentPresentation: Bool {
        !isRetired && walletAccess.hasCurrentPresentation && viewIfLoaded?.window?.contentViewController === self
    }

    private func validateManagementActions() -> Bool { walletAccess.validateCurrentAccess() && hasCurrentPresentation }

    func retire() {
        retireImport()
    }

    private func retireImport() {
        guard !isRetired else { return }
        importState.retire()
        Window.clearSecretInput(passwordPrompt?.accessoryView as? NSTextField)
        if let passwordPrompt, NSApp.modalWindow === passwordPrompt.window { NSApp.abortModal() }
        passwordPrompt?.window.orderOut(nil)
        passwordPrompt = nil
        if isViewLoaded {
            Window.clearSecretInput(textField)
            textField.isEnabled = false
        }
    }

    isolated deinit {
        Window.clearSecretInput(textField)
    }

    override func loadView() {
        textField.delegate = self
        textField.cell?.allowsUndo = false
        textField.cell?.wraps = true
        textField.usesSingleLineMode = false
        textField.lineBreakMode = .byWordWrapping
        textField.isAutomaticTextCompletionEnabled = false
        textField.placeholderString = Strings.importWalletTextFieldPlaceholder
        textField.setAccessibilityIdentifier("wallet.import.input")
        textField.isEnabled = !isRetired
        hostWalletScreen {
            WalletImportScreen(state: importState, field: textField,
                               cancel: { [weak self] in self?.cancel() },
                               submit: { [weak self] in self?.submit() })
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if hasCurrentPresentation { view.window?.makeFirstResponder(textField) }
    }

    func submit() {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        importState.submit(prepareStore: dependencies.prepareStore, importWallet: dependencies.importWallet) { reply in
            reply(showPasswordAlert())
        }
    }

    private func showPasswordAlert() -> String? {
        guard validateManagementActions() else { return nil }
        let alert = NSAlert()
        alert.messageText = Strings.enterKeystorePassword
        alert.alertStyle = .informational
        alert.addButton(withTitle: Strings.ok)
        alert.addButton(withTitle: Strings.cancel)

        let passwordTextField = NSSecureTextField(
            frame: NSRect(x: 0, y: 0, width: 160, height: 20)
        )
        passwordTextField.bezelStyle = .roundedBezel
        alert.accessoryView = passwordTextField
        passwordTextField.isAutomaticTextCompletionEnabled = false
        passwordTextField.cell?.allowsUndo = false
        passwordTextField.alignment = .center

        alert.window.initialFirstResponder = passwordTextField
        passwordPrompt = alert
        defer {
            Window.clearSecretInput(passwordTextField)
            if passwordPrompt === alert { passwordPrompt = nil }
        }
        guard dependencies.runPasswordPrompt(alert) == .alertFirstButtonReturn,
              hasCurrentPresentation, walletAccess.beginAction() else { return nil }
        return passwordTextField.stringValue
    }

    private func handleImport(_ event: WalletImportState.Event) {
        let phase = importState.phase
        if phase == .preparing {
            let input = textField.stringValue
            Window.clearSecretInput(textField)
            guard hasCurrentPresentation else { return }
            textField.isEnabled = false
            textField.stringValue = input
        } else {
            textField.isEnabled = phase.acceptsInput || phase == .prompting
        }

        switch event {
        case .changed: break
        case .failed(let message): presentMessageAlert(message, style: .critical)
        case .imported(let wallet): showAccountsList(newWalletId: wallet.id)
        }
    }

    private func showAccountsList(newWalletId: String?) {
        guard validateManagementActions() else { return }
        guard let window = viewIfLoaded?.window?.windowController as? WalletWindowController else { return }
        let accountsListViewController = AccountsListViewController(access: walletAccess)
        accountsListViewController.newWalletId = newWalletId
        window.installProtectedContent(accountsListViewController, access: walletAccess)
    }

    func cancel() {
        guard importState.phase.allowsCancellation, hasCurrentPresentation, walletAccess.beginAction() else { return }
        showAccountsList(newWalletId: nil)
    }

}

extension ImportViewController: NSTextFieldDelegate {

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        handleEditingCommand(commandSelector, in: textView)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard importState.phase.acceptsInput, hasCurrentPresentation, walletAccess.beginAction() else { return }
        importState.validate(using: dependencies.validate)
    }

}

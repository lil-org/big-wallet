import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

class ImportViewController: NSViewController, NativeWalletProtectedContent {
    @MainActor
    struct Dependencies {
        var validate = WalletImportState.validateInput
        var prepareStore = WalletImportState.prepareStore
        var importWallet = WalletImportState.importWallet
        var runPasswordPrompt: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    }

    let walletAccess: NativeWalletAccess

    init?(coder: NSCoder, access: NativeWalletAccess) {
        walletAccess = access
        super.init(coder: coder)
    }

    required init?(coder: NSCoder) { return nil }

    static func with(access: NativeWalletAccess) -> ImportViewController {
        instantiate(ImportViewController.self) { ImportViewController(coder: $0, access: access) }
    }
    var dependencies = Dependencies()
    private lazy var importState = WalletImportState(
        readInput: { [weak self] in self?.textField?.stringValue },
        validateAccess: { [weak self] in self?.validateManagementActions() == true },
        requireAccess: { [walletAccess] in try walletAccess.requireCurrentAccess() },
        onEvent: { [weak self] in self?.handleImport($0) }
    )
    let validationLabel = NSTextField(wrappingLabelWithString: "")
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
            okButton.isEnabled = false
            cancelButton.isEnabled = false
        }
    }
    
    @IBOutlet weak var titleTextField: NSTextField!
    @IBOutlet weak var textField: NSTextField! {
        didSet {
            textField.delegate = self
            textField.cell?.allowsUndo = false
            textField.placeholderString = Strings.importWalletTextFieldPlaceholder
        }
    }
    
    @IBOutlet weak var cancelButton: NSButton!
    @IBOutlet weak var okButton: NSButton!
    
    isolated deinit {
        Window.clearSecretInput(textField)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        cancelButton.title = Strings.cancel
        okButton.title = Strings.ok
        titleTextField.stringValue = Strings.importWallet.replacingOccurrences(of: " ", with: "\n")
        validationLabel.textColor = .systemRed
        validationLabel.font = .preferredFont(forTextStyle: .caption1)
        validationLabel.alignment = .center
        validationLabel.translatesAutoresizingMaskIntoConstraints = false
        validationLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        view.addSubview(validationLabel)
        NSLayoutConstraint.activate([
            validationLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            validationLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            validationLabel.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 4),
            validationLabel.bottomAnchor.constraint(lessThanOrEqualTo: cancelButton.topAnchor, constant: -4)
        ])
    }

    @IBAction func actionButtonTapped(_ sender: Any) {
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
        okButton.isEnabled = importState.canSubmit
        okButton.title = importState.submitTitle
        cancelButton.isEnabled = phase.allowsCancellation
        validationLabel.stringValue = importState.inputError ?? ""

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
    
    @IBAction func cancelButtonTapped(_ sender: NSButton) {
        guard hasCurrentPresentation, walletAccess.beginAction() else { return }
        showAccountsList(newWalletId: nil)
    }
    
}

extension ImportViewController: NSTextFieldDelegate {
    
    func controlTextDidChange(_ obj: Notification) {
        guard importState.phase.acceptsInput, hasCurrentPresentation, walletAccess.beginAction() else { return }
        importState.validate(using: dependencies.validate)
    }
    
}

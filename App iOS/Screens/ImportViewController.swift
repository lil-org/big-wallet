import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import UIKit

final class SecretImportTextView: UITextView {
    private struct ObservedManager {
        weak var value: UndoManager?
    }

    private var editingUndoManagers = [ObservedManager]()

    override func becomeFirstResponder() -> Bool {
        let becameFirstResponder = super.becomeFirstResponder()
        if becameFirstResponder { captureUndoManager() }
        return becameFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        captureUndoManager()
        return super.resignFirstResponder()
    }

    private func captureUndoManager() {
        editingUndoManagers.removeAll { $0.value == nil }
        guard let manager = undoManager, !editingUndoManagers.contains(where: { $0.value === manager }) else { return }
        editingUndoManagers.append(ObservedManager(value: manager))
    }

    func clearSecretDraft() {
        captureUndoManager()
        let retainedManagers = editingUndoManagers.compactMap(\.value)
        retainedManagers.forEach { $0.removeAllActions() }
        text = nil
        captureUndoManager()
        retainedManagers.forEach { $0.removeAllActions() }
        editingUndoManagers.compactMap(\.value).forEach { $0.removeAllActions() }
        editingUndoManagers.removeAll()
    }
}

class ImportViewController: WalletAccessViewController {
    var completion: ((Bool) -> Void)?
    var validateWalletInput = WalletImportState.validateInput
    var prepareStore = WalletImportState.prepareStore
    var importWallet = WalletImportState.importWallet
    var makePasswordPrompt: @MainActor () -> LocalAuthentication.AlertRequest = { .init() }

    private var layoutTask: Task<Void, Never>?
    private var passwordPrompt: LocalAuthentication.AlertRequest?
    private lazy var importState = WalletImportState(
        readInput: { [weak self] in self?.textView?.text },
        validateAccess: { [weak self] in self?.validateCurrentAccess() == true },
        requireAccess: { [weak self] in
            guard let self else { throw CancellationError() }
            return try requireCurrentAccess()
        },
        onEvent: { [weak self] in self?.handleImport($0) }
    )
    private var phase: WalletImportState.Phase { importState.phase }
    var isRetired: Bool { phase == .retired }
    let validationLabel = UILabel()
    private let titleHeader = AdaptiveLargeTitleHeaderView()

    @IBOutlet private weak var formScrollView: WalletActivityScrollView?
    @IBOutlet private weak var inputTopConstraint: NSLayoutConstraint?
    @IBOutlet weak var placeholderLabel: UILabel! {
        didSet { placeholderLabel.text = Strings.importWalletTextFieldPlaceholder }
    }
    @IBOutlet weak var pasteButton: UIButton!
    @IBOutlet weak var okButton: UIButton!
    @IBOutlet weak var textView: UITextView! {
        didSet {
            textView.delegate = self
            textView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
            textView.layer.cornerRadius = 5
            textView.layer.borderWidth = CGFloat.pixel(displayScale: textView.traitCollection.displayScale)
            textView.layer.borderColor = UIColor.separator.cgColor
        }
    }

    isolated deinit {
        layoutTask?.cancel()
        passwordPrompt?.cancel()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        let dismissal = importState.beginDismissal()
        if let transitionCoordinator,
           transitionCoordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
               guard let self else { return }
               guard context.isCancelled else { retireImport(); return }
               if let dismissal, importState.cancelDismissal(dismissal) { validateInput(proceedIfValid: false) }
           }) { return }
        retireImport()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        layoutTask?.cancel()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { retireImport() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        okButton.setTitle(Strings.ok, for: .normal)
        pasteButton.setTitle(Strings.paste, for: .normal)
        hideSystemTitleForAdaptiveLargeTitle()
        if let formScrollView {
            formScrollView.accessibilityInteraction = { [weak self] in
                guard let self, phase.acceptsInput else { return false }
                return beginWalletAction()
            }
            formScrollView.contentInsetAdjustmentBehavior = .never
            formScrollView.addSubview(titleHeader)
            formScrollView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor).isActive = true
        }
        validationLabel.font = .preferredFont(forTextStyle: .footnote)
        validationLabel.adjustsFontForContentSizeCategory = true
        validationLabel.textColor = .systemRed
        validationLabel.numberOfLines = 0
        validationLabel.translatesAutoresizingMaskIntoConstraints = false
        validationLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.superview?.addSubview(validationLabel)
        NSLayoutConstraint.activate([
            validationLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            validationLabel.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
            validationLabel.topAnchor.constraint(equalTo: textView.bottomAnchor, constant: 6),
            validationLabel.bottomAnchor.constraint(lessThanOrEqualTo: okButton.topAnchor, constant: -6)
        ])
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: Strings.cancel, style: .plain, target: self, action: #selector(cancelImport))
        okButton.configurationUpdateHandler = { [weak self] button in
            let isWaiting = self?.phase.isWaiting == true
            let title = self?.importState.submitTitle ?? Strings.ok
            button.configuration?.title = isWaiting ? "" : title
            button.configuration?.showsActivityIndicator = isWaiting
        }
        updatePhasePresentation()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let formScrollView, let inputTopConstraint, formScrollView.bounds.width > 0 {
            let top = titleHeader.update(title: Strings.importWallet, width: formScrollView.bounds.width) + 18
            if inputTopConstraint.constant != top { inputTopConstraint.constant = top }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !isRetired, validateCurrentAccess() else { return }
        layoutTask?.cancel()
        layoutTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, !isRetired, validateCurrentAccess() else { return }
            navigationController?.navigationBar.sizeToFit()
            textView.becomeFirstResponder()
        }
    }

    @IBAction func pasteButtonTapped(_ sender: Any) {
        guard phase.acceptsInput, beginWalletAction() else { return }
        if let text = UIPasteboard.general.string {
            textView.text = text
            validateInput(proceedIfValid: false)
        }
    }

    @IBAction func okButtonTapped(_ sender: Any) {
        guard !isRetired, beginWalletAction() else { return }
        attemptImportWithCurrentInput()
    }

    private func attemptImportWithCurrentInput() {
        importState.submit(prepareStore: prepareStore, importWallet: importWallet, requestPassword: requestPassword)
    }

    private func requestPassword(_ reply: @escaping WalletImportState.PasswordReply) {
        let prompt = makePasswordPrompt()
        passwordPrompt = prompt
        Task { [weak self, prompt] in
            let password = await prompt.present(from: { [weak self] in
                guard let self, passwordPrompt === prompt, validateCurrentAccess() else { return nil }
                return self
            }, title: Strings.enterKeystorePassword, message: nil, requestsPassword: true,
                authorizeConfirmation: { [weak self, weak prompt] in
                    guard let self, let prompt, passwordPrompt === prompt else { return false }
                    return beginWalletAction()
                })
            guard let self, passwordPrompt === prompt else { return }
            passwordPrompt = nil
            reply(password)
        }
    }

    private func handleImport(_ event: WalletImportState.Event) {
        switch event {
        case .changed:
            updatePhasePresentation()
        case .failed(let message):
            updatePhasePresentation()
            showMessageAlert(text: message)
        case .imported:
            let completion = completion
            retireImport()
            dismiss(animated: true)
            completion?(true)
        }
    }

    @objc func cancelImport() {
        guard !isRetired, beginWalletAction() else { return }
        retireImport()
        dismiss(animated: true)
    }

    private func retireImport() {
        guard !isRetired else { return }
        importState.retire()
        layoutTask?.cancel()
        layoutTask = nil
        passwordPrompt?.cancel()
        passwordPrompt = nil
        if let textView = textView as? SecretImportTextView { textView.clearSecretDraft() }
        else { textView?.text = nil }
        clearPresentedWalletInputs()
        viewIfLoaded?.endEditing(true)
        completion = nil
        updatePhasePresentation()
    }

    private func updatePhasePresentation() {
        guard isViewLoaded else { return }
        view.isUserInteractionEnabled = !phase.isWaiting && !isRetired
        let presentedImport: UIViewController = navigationController ?? self
        presentedImport.isModalInPresentation = phase.isWaiting
        navigationItem.leftBarButtonItem?.isEnabled = phase.allowsCancellation
        okButton?.isEnabled = importState.canSubmit
        validationLabel.text = importState.inputError
        pasteButton?.isEnabled = phase.acceptsInput
        okButton?.setNeedsUpdateConfiguration()
    }

    private func validateInput(proceedIfValid: Bool) {
        placeholderLabel.isHidden = !textView.text.isEmpty
        importState.validate(using: validateWalletInput) { [weak self] in
            if proceedIfValid { self?.attemptImportWithCurrentInput() }
        }
    }

    override func walletAccessDidLock() {
        retireImport()
        super.walletAccessDidLock()
    }
}

extension ImportViewController: UITextViewDelegate {
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard phase.acceptsInput, beginWalletAction() else { return false }
        if text == "\n" {
            validateInput(proceedIfValid: true)
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard phase.acceptsInput, beginWalletAction() else { return }
        validateInput(proceedIfValid: false)
    }
}

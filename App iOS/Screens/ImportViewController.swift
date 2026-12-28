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
    private enum Phase {
        case editing, prompting, preparing, importing, failed, dismissing, retired

        var acceptsInput: Bool { self == .editing || self == .failed }
        var isWaiting: Bool { self == .preparing || self == .importing }
        var allowsCancellation: Bool { self != .importing && self != .dismissing && self != .retired }
    }

    var completion: ((Bool) -> Void)?
    var validateWalletInput: @MainActor (String) async -> WalletsManager.InputValidationResult = {
        await ApplicationServices.shared.wallets.validateWalletInput($0)
    }
    var prepareStore: @MainActor () async -> Bool = {
        let wallets = ApplicationServices.shared.wallets
        if wallets.isStoreReady { return true }
        return await wallets.reloadFromStore()
    }
    var importWallet: @MainActor (String, String?, WalletAccessSession) async throws -> WalletSnapshot = {
        try await ApplicationServices.shared.wallets.addWallet(input: $0, inputPassword: $1, access: $2)
    }
    var makePasswordPrompt: @MainActor () -> LocalAuthentication.AlertRequest = { .init() }

    private var layoutTask: Task<Void, Never>?
    private var validationTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var passwordPrompt: LocalAuthentication.AlertRequest?
    private var validationGeneration: UInt64 = 0
    private var submissionGeneration: UInt64 = 0
    private var phase = Phase.editing
    var isRetired: Bool { phase == .retired }
    private var inputValidationResult = WalletsManager.InputValidationResult.invalid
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
        validationTask?.cancel()
        importTask?.cancel()
        passwordPrompt?.cancel()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true else { return }
        let previousPhase = phase
        let validationPending = validationTask != nil
        if phase.acceptsInput {
            cancelValidation()
            setPhase(.dismissing)
        }
        if let transitionCoordinator,
           transitionCoordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
               guard let self else { return }
               guard context.isCancelled else { retireImport(); return }
               guard phase == .dismissing else { return }
               setPhase(previousPhase)
               if validationPending { validateInput(proceedIfValid: false) }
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
            let title = self?.phase == .failed ? Strings.tryAgain : Strings.ok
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
        guard phase.acceptsInput, inputValidationResult.canSubmit, validateCurrentAccess() else { return }
        cancelValidation()
        submissionGeneration &+= 1
        let generation = submissionGeneration
        let input = textView.text ?? ""
        let needsPassword = inputValidationResult == .requiresPassword
        let makePrompt = makePasswordPrompt
        let prepareStore = prepareStore
        let importWallet = importWallet
        setPhase(needsPassword ? .prompting : .preparing)
        importTask = Task { [weak self] in
            guard self?.validateSubmission(generation) == true else { return }
            let password: String?
            if needsPassword {
                let prompt = makePrompt()
                self?.passwordPrompt = prompt
                password = await prompt.present(from: { [weak self] in
                    guard let self, validateSubmission(generation) else { return nil }
                    return self
                }, title: Strings.enterKeystorePassword, message: nil, requestsPassword: true,
                    authorizeConfirmation: { [weak self] in
                        guard let self, validateSubmission(generation) else { return false }
                        return beginWalletAction()
                    })
                guard self?.validateSubmission(generation) == true else { return }
                self?.passwordPrompt = nil
                guard password != nil else {
                    self?.importTask = nil
                    self?.setPhase(.editing)
                    return
                }
            } else {
                password = nil
            }
            self?.setPhase(.preparing)
            let result: Result<WalletSnapshot, Error>
            do {
                guard await prepareStore() else { throw WalletsManager.LoadFailure.unavailable }
                guard self?.validateSubmission(generation) == true else { return }
                guard let self else { return }
                setPhase(.importing)
                let session = try requireCurrentAccess()
                result = .success(try await importWallet(input, password, session))
            }
            catch { result = .failure(error) }
            guard let self, validateSubmission(generation) else { return }
            self.importTask = nil
            switch result {
            case .success:
                let completion = completion
                retireImport()
                dismiss(animated: true)
                completion?(true)
            case .failure(let error):
                setPhase(.failed)
                let message: String
                if error is WalletsManager.LoadFailure { message = Strings.failedToLoad }
                else if error as? WalletImportError == .limitExceeded { message = Strings.walletImportLimitExceeded }
                else { message = Strings.failedToImportWallet }
                showMessageAlert(text: message)
            }
        }
    }

    private func validateSubmission(_ generation: UInt64) -> Bool {
        !Task.isCancelled && !isRetired && submissionGeneration == generation && validateCurrentAccess()
    }

    @objc func cancelImport() {
        guard !isRetired, beginWalletAction() else { return }
        retireImport()
        dismiss(animated: true)
    }

    private func retireImport() {
        guard !isRetired else { return }
        phase = .retired
        submissionGeneration &+= 1
        cancelValidation()
        layoutTask?.cancel()
        layoutTask = nil
        importTask?.cancel()
        importTask = nil
        passwordPrompt?.cancel()
        passwordPrompt = nil
        if let textView = textView as? SecretImportTextView { textView.clearSecretDraft() }
        else { textView?.text = nil }
        clearPresentedWalletInputs()
        viewIfLoaded?.endEditing(true)
        inputValidationResult = .invalid
        completion = nil
        updatePhasePresentation()
    }

    private func setPhase(_ phase: Phase) {
        guard !isRetired else { return }
        self.phase = phase
        updatePhasePresentation()
    }

    private func updatePhasePresentation() {
        guard isViewLoaded else { return }
        view.isUserInteractionEnabled = !phase.isWaiting && !isRetired
        let presentedImport: UIViewController = navigationController ?? self
        presentedImport.isModalInPresentation = phase.isWaiting
        navigationItem.leftBarButtonItem?.isEnabled = phase.allowsCancellation
        okButton?.isEnabled = phase.acceptsInput && inputValidationResult.canSubmit
        validationLabel.text = inputValidationResult == .inputTooLarge ? Strings.importInputTooLarge : nil
        pasteButton?.isEnabled = phase.acceptsInput
        okButton?.setNeedsUpdateConfiguration()
    }

    private func cancelValidation() {
        validationGeneration &+= 1
        validationTask?.cancel()
        validationTask = nil
    }

    private func validateInput(proceedIfValid: Bool) {
        guard phase.acceptsInput, validateCurrentAccess() else { return }
        inputValidationResult = .invalid
        setPhase(.editing)
        placeholderLabel.isHidden = !textView.text.isEmpty
        cancelValidation()
        let generation = validationGeneration
        let input = textView.text ?? ""
        let validate = validateWalletInput
        validationTask = Task { [weak self] in
            let result = await validate(input)
            guard let self, !Task.isCancelled, !isRetired, validationGeneration == generation,
                  validateCurrentAccess(), textView.text == input else { return }
            validationTask = nil
            inputValidationResult = result
            updatePhasePresentation()
            if result.canSubmit && proceedIfValid { attemptImportWithCurrentInput() }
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

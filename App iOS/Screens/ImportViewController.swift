import WalletDomain
import WalletAuthority
import SwiftUI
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
    private(set) lazy var importState = WalletImportState(
        readInput: { [weak self] in self?.textView.text },
        validateAccess: { [weak self] in self?.validateCurrentAccess() == true },
        requireAccess: { [weak self] in
            guard let self else { throw CancellationError() }
            return try requireCurrentAccess()
        },
        onEvent: { [weak self] in self?.handleImport($0) }
    )
    private var phase: WalletImportState.Phase { importState.phase }
    var isRetired: Bool { phase == .retired }
    let textView = SecretImportTextView()
    let formScrollView = WalletActivityScrollView()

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
        guard hasCurrentWalletPresentation else { retireImport(); return }
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: Strings.cancel, style: .plain, target: self, action: #selector(cancelImport))
        textView.delegate = self
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.backgroundColor = .clear
        textView.font = UIFontMetrics(forTextStyle: .title3).scaledFont(for: .systemFont(ofSize: 21))
        textView.adjustsFontForContentSizeCategory = true
        textView.accessibilityLabel = Strings.importWalletTextFieldPlaceholder
        textView.accessibilityIdentifier = "wallet.import.input"
        formScrollView.accessibilityInteraction = { [weak self] in
            guard let self, phase.acceptsInput else { return false }
            return beginWalletAction()
        }
        formScrollView.contentInsetAdjustmentBehavior = .never
        formScrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(formScrollView)
        let screen = WalletImportScreen(state: importState, field: textView,
                                        paste: { [weak self] in self?.paste() },
                                        submit: { [weak self] in self?.submit() })
        let host = UIHostingController(rootView: screen)
        host.sizingOptions = [.intrinsicContentSize]
        host.safeAreaRegions = []
        addChild(host)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        formScrollView.addSubview(host.view)
        let content = formScrollView.contentLayoutGuide
        NSLayoutConstraint.activate([
            formScrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            formScrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            formScrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            formScrollView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            host.view.widthAnchor.constraint(equalTo: formScrollView.frameLayoutGuide.widthAnchor),
            host.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: content.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        host.didMove(toParent: self)
        updatePhasePresentation()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !isRetired, validateCurrentAccess() else { return }
        layoutTask?.cancel()
        layoutTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, !isRetired, validateCurrentAccess() else { return }
            _ = textView.becomeFirstResponder()
        }
    }

    private func paste() {
        guard phase.acceptsInput, beginWalletAction() else { return }
        if let text = UIPasteboard.general.string {
            textView.text = text
            validateInput(proceedIfValid: false)
        }
    }

    func submit() {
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
        textView.clearSecretDraft()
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
    }

    private func validateInput(proceedIfValid: Bool) {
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

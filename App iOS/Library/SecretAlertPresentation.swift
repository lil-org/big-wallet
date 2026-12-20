import WalletDomain
import WalletAuthority
import WalletNetworking
import UIKit

@MainActor
final class SecretAlertPresentation {
    typealias Token = SecretPresentationSession.Token

    private let session: SecretPresentationSession
    private let validateSource: () -> Bool
    private let beginCopy: () -> Bool
    private let pasteboardChangeCount: () -> Int
    private let copy: (String) -> Bool
    private(set) var alert: UIAlertController?
    private var onFailure: ((_ copying: Bool) -> Void)?
    private var onEnd: (() -> Void)?
    private var isReportingFailure = false

    var isFinishingFailedValidation: Bool { session.isFinishingFailedValidation || isReportingFailure }

    init(
        validateSource: @escaping () -> Bool,
        validateExport: @escaping @MainActor (WalletExportedSecret) async throws -> Bool,
        beginCopy: @escaping () -> Bool = { true },
        pasteboardChangeCount: @escaping () -> Int = { UIPasteboard.general.changeCount },
        copy: @escaping (String) -> Bool = { SecretClipboard.shared.copy($0) }
    ) {
        self.validateSource = validateSource
        session = SecretPresentationSession(validateExport: validateExport)
        self.beginCopy = beginCopy
        self.pasteboardChangeCount = pasteboardChangeCount
        self.copy = copy
    }

    isolated deinit {
        invalidate()
    }

    func begin(onEnd: (() -> Void)? = nil) -> Token? {
        invalidate()
        guard validateSource() else { return nil }
        self.onEnd = onEnd
        return session.begin()
    }

    func validate(_ token: Token) -> Bool {
        guard session.isCurrent(token), validateSource() else { return false }
        return session.isCurrent(token)
    }

    func show(_ secret: WalletExportedSecret, title: String, token: Token, onFailure: ((_ copying: Bool) -> Void)? = nil,
              from presenter: UIViewController, completion: (() -> Void)? = nil) {
        guard validate(token) else { secret.invalidate(); invalidate(ifCurrent: token); return }
        guard session.store(secret, for: token) else { return }
        self.onFailure = { [weak presenter] copying in
            if presenter != nil { onFailure?(copying) }
        }
        session.validate(token) { [weak self, weak presenter] outcome in
            guard let self, let export = handleValidation(outcome, for: token) else { return }
            guard let presenter, validate(token), presenter.presentedViewController == nil else {
                invalidate(ifCurrent: token)
                return
            }
            present(export, title: title, token: token, from: presenter, completion: completion)
        }
    }

    private func present(_ secret: WalletExportedSecret, title: String, token: Token, from presenter: UIViewController, completion: (() -> Void)?) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        guard secret.withText({ alert.message = $0 }) else { invalidate(ifCurrent: token); return }
        alert.addAction(UIAlertAction(title: Strings.copy, style: .default) { [weak self] _ in
            self?.finish(token, copying: true)
        })
        alert.addAction(UIAlertAction(title: Strings.ok, style: .default) { [weak self] _ in
            self?.finish(token, copying: false)
        })
        self.alert = alert
        presenter.present(alert, animated: true) { [weak self, weak alert] in
            if let alert, self?.alert !== alert {
                alert.viewIfLoaded?.isHidden = true
                alert.dismissAfterCurrentTransition(animated: false)
            }
            completion?()
        }
    }

    func finish(_ token: Token, copying: Bool) {
        guard session.isCurrent(token), !isReportingFailure else { return }
        guard copying else { invalidate(ifCurrent: token); return }
        session.validateCopy(token, changeCount: pasteboardChangeCount, begin: {
            alert?.message = nil
            return validate(token) && beginCopy()
        }) { [weak self] outcome, changeCount in
            guard let self, let export = handleValidation(outcome, for: token, copying: true) else { return }
            guard validate(token) else { invalidate(ifCurrent: token); return }
            var copied = false
            export.withText { text in copied = pasteboardChangeCount() == changeCount && copy(text) }
            export.invalidate()
            if copied { invalidate(ifCurrent: token) }
            else { reportFailure(for: token, copying: true) }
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

    private func reportFailure(for token: Token, copying: Bool) {
        guard session.isCurrent(token), !isReportingFailure else { return }
        isReportingFailure = true
        let report = { @MainActor [weak self] in
            guard let self, session.isCurrent(token) else { return }
            let notify = validate(token) ? onFailure : nil
            invalidate(ifCurrent: token)
            notify?(copying)
        }
        if let previous = alert {
            alert = nil
            previous.message = nil
            previous.viewIfLoaded?.isHidden = true
            previous.dismissAfterCurrentTransition(animated: false, completion: report)
        } else {
            report()
        }
    }

    func invalidate(ifCurrent token: Token? = nil) {
        if let token, !session.isCurrent(token) { return }
        let completion = onEnd
        onEnd = nil
        onFailure = nil
        isReportingFailure = false
        session.invalidate()
        let previous = alert
        alert = nil
        previous?.message = nil
        previous?.viewIfLoaded?.isHidden = true
        previous?.dismissAfterCurrentTransition(animated: false)
        completion?()
    }

    func sourceDidChange() {
        guard !isReportingFailure else { return }
        alert?.message = nil
        session.sourceDidChange { [weak self] token, outcome in
            guard let self, let export = handleValidation(outcome, for: token) else { return }
            guard validate(token), let alert,
                  export.withText({ alert.message = $0 }) else { invalidate(ifCurrent: token); return }
        }
    }
}

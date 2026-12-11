import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

class WaitingViewController: NSViewController, NativeWindowContentRetirement {
    
    private var reason = ""
    private var detail: String?
    private var isWorking = true
    private var closeCompletion: (() -> Void)?
    private var retryAction: (() -> Void)?
    
    @IBOutlet weak var progressIndicator: NSProgressIndicator!
    @IBOutlet weak var titleLabel: NSTextField!
    @IBOutlet weak var okButton: NSButton!
    let detailScrollView = NSTextView.scrollableTextView()

    static func with(
        reason: String,
        detail: String? = nil,
        isWorking: Bool = true,
        retryAction: (() -> Void)? = nil,
        closeCompletion: (() -> Void)? = nil
    ) -> WaitingViewController {
        let controller = instantiate(WaitingViewController.self)
        controller.reason = reason
        controller.detail = detail
        controller.isWorking = isWorking
        controller.retryAction = retryAction
        controller.closeCompletion = closeCompletion
        return controller
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        detailScrollView.translatesAutoresizingMaskIntoConstraints = false
        detailScrollView.borderType = .noBorder
        detailScrollView.drawsBackground = false
        detailScrollView.hasVerticalScroller = true
        detailScrollView.autohidesScrollers = true
        if let text = detailScrollView.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.font = .preferredFont(forTextStyle: .body, options: [:])
            text.alignment = .center
        }
        view.addSubview(detailScrollView)
        NSLayoutConstraint.activate([
            detailScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            detailScrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            detailScrollView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            detailScrollView.bottomAnchor.constraint(equalTo: okButton.topAnchor, constant: -12)
        ])
        update(reason: reason, detail: detail, isWorking: isWorking, retryAction: retryAction)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if closeCompletion != nil { view.window?.delegate = self }
    }

    func update(reason: String, detail: String? = nil, isWorking: Bool = true, retryAction: (() -> Void)? = nil) {
        self.reason = reason
        self.detail = detail
        self.isWorking = isWorking
        self.retryAction = retryAction
        guard isViewLoaded else { return }
        titleLabel.stringValue = reason
        detailScrollView.isHidden = detail == nil
        let detailText = detail ?? ""
        if let text = detailScrollView.documentView as? NSTextView, text.string != detailText {
            text.string = detailText
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        okButton.title = retryAction == nil ? Strings.ok : Strings.tryAgain
        progressIndicator.isHidden = !isWorking || retryAction != nil
        if isWorking && retryAction == nil { progressIndicator.startAnimation(nil) }
        else { progressIndicator.stopAnimation(nil) }
    }

    @IBAction func actionButtonTapped(_ sender: Any) {
        guard isViewLoaded, okButton.isEnabled else { return }
        if let retryAction { retryAction() }
        else { Window.closeWindow(idToClose: view.window?.windowNumber) }
    }

    func retire() {
        closeCompletion = nil
        retryAction = nil
        if isViewLoaded { okButton.isEnabled = false }
    }
    
}

extension WaitingViewController: NSWindowDelegate {

    func windowWillClose(_ notification: Notification) {
        closeCompletion?()
    }

}

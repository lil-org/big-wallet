import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

class ApproveViewController: NSViewController, NativeWalletProtectedContent {

    let walletAccess: NativeWalletAccess

    init?(coder: NSCoder, access: NativeWalletAccess) {
        walletAccess = access
        super.init(coder: coder)
    }

    required init?(coder: NSCoder) { return nil }

    enum Decision {
        case rejected
        case approved(solanaCluster: Solana.Cluster?)
    }

    @IBOutlet weak var buttonsStackView: NSStackView!
    @IBOutlet weak var progressIndicator: NSProgressIndicator!
    @IBOutlet weak var titleLabel: NSTextField!
    @IBOutlet var metaTextView: NSTextView!
    @IBOutlet weak var okButton: NSButton!
    @IBOutlet weak var cancelButton: NSButton!
    @IBOutlet weak var peerNameLabel: NSTextField!
    
    private var subject: ApprovalSubject!
    private var approveTitle: String!
    private var meta: String!
    private var account: WalletAccount!
    private var completion: ((ApproveViewController, Decision) -> Void)!
    private enum DecisionState { case reviewing, authenticating, finished }
    private var decisionState = DecisionState.reviewing
    private var isRetiredForAccess = false
    private var review: NativeApprovalReview!
    private var walletId: String!
    var metadata = ApplicationServices.shared.metadata
    private var displayedAccountName: String?
    private var solanaClusterOptions: SolanaClusterOptions?
    private var selectedCluster: Solana.Cluster?
    var localWindowCloseCompletion: (() -> Void)?
    private weak var clusterPopUpButton: NSPopUpButton?
    private var canApprove: Bool {
        return !isRetiredForAccess && review.isActive && decisionState == .reviewing && (solanaClusterOptions == nil || selectedCluster != nil)
    }

    func retire() {
        isRetiredForAccess = true
        invalidateNativeApprovalReview()
        meta = nil
        selectedCluster = nil
        if isViewLoaded { Window.clearText(in: view) }
    }
    
    static func with(subject: ApprovalSubject,
                     meta: String,
                     account: WalletAccount,
                     walletId: String,
                     solanaClusterOptions: SolanaClusterOptions? = nil,
                     review: NativeApprovalReview,
                     access: NativeWalletAccess,
                     completion: @escaping (ApproveViewController, Decision) -> Void) -> ApproveViewController {
        let new = instantiate(ApproveViewController.self) { ApproveViewController(coder: $0, access: access) }
        new.walletId = walletId
        new.review = review
        new.completion = completion
        new.subject = subject
        new.meta = meta
        new.account = account
        new.approveTitle = subject.title
        new.solanaClusterOptions = solanaClusterOptions
        new.selectedCluster = solanaClusterOptions?.suggestedCluster
        return new
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        review.register(self)
        guard walletAccess.validateCurrentAccess(), review.isActive else { return }
        (metaTextView.enclosingScrollView?.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isRetiredForAccess, review.isActive,
                  viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }
        
        okButton.title = Strings.ok
        cancelButton.title = Strings.cancel
        okButton.setAccessibilityIdentifier("safari.approval.approve")
        cancelButton.setAccessibilityIdentifier("safari.approval.reject")
        
        titleLabel.stringValue = approveTitle
        NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedMeta), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedMeta), name: .walletDisplayNamesChanged, object: nil)
        updateDisplayedMeta()
        configureSolanaClusterSelectionIfNeeded()
        updateOkButtonState()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !isRetiredForAccess else { return }
        let peer = nativeApprovalPeer
        peerNameLabel.stringValue = peer?.name ?? ""
        peerNameLabel.superview?.isHidden = peer == nil
        view.window?.delegate = nil
        view.window?.makeFirstResponder(view)
    }
    
    func enableWaiting() {
        guard !isRetiredForAccess, subject == .approveTransaction else { return }
        buttonsStackView.isHidden = true
        clusterPopUpButton?.isHidden = true
        progressIndicator.isHidden = false
        progressIndicator.startAnimation(nil)
        titleLabel.stringValue = Strings.sendingTransaction
    }

    private func configureSolanaClusterSelectionIfNeeded() {
        guard let solanaClusterOptions else { return }

        let popUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
        popUpButton.controlSize = .small
        popUpButton.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        popUpButton.target = self
        popUpButton.action = #selector(solanaClusterSelectionChanged(_:))
        popUpButton.translatesAutoresizingMaskIntoConstraints = false

        popUpButton.addItem(withTitle: Strings.selectNetwork)
        for cluster in solanaClusterOptions.clusters {
            popUpButton.addItem(withTitle: solanaClusterOptions.description(for: cluster))
            popUpButton.lastItem?.representedObject = cluster
        }
        if let selectedCluster,
           let index = solanaClusterOptions.clusters.firstIndex(of: selectedCluster) {
            popUpButton.selectItem(at: index + 1)
        }

        view.addSubview(popUpButton)
        clusterPopUpButton = popUpButton

        var constraints = [
            popUpButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            popUpButton.widthAnchor.constraint(equalToConstant: 190),
            popUpButton.bottomAnchor.constraint(equalTo: buttonsStackView.topAnchor, constant: -3),
        ]
        if let scrollView = metaTextView.enclosingScrollView {
            constraints.append(popUpButton.topAnchor.constraint(greaterThanOrEqualTo: scrollView.bottomAnchor, constant: 3))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @objc private func solanaClusterSelectionChanged(_ sender: NSPopUpButton) {
        guard review.isActive, decisionState == .reviewing, walletAccess.beginAction() else { return }
        guard solanaClusterOptions != nil else { return }
        selectedCluster = sender.selectedItem?.representedObject as? Solana.Cluster
        updateOkButtonState()
    }

    private func updateOkButtonState() {
        okButton.isEnabled = canApprove
        cancelButton.isEnabled = !isRetiredForAccess && review.isActive && decisionState == .reviewing
        clusterPopUpButton?.isEnabled = cancelButton.isEnabled
    }
    
    @objc private func updateDisplayedMeta() {
        guard !isRetiredForAccess, decisionState != .finished, review.isActive, walletAccess.validateCurrentAccess() else { return }
        let name = metadata.getAccountName(walletId: walletId, account: account) ?? account.croppedAddress
        guard name != displayedAccountName else { return }
        let fullString = NSMutableAttributedString(attributedString: NSAttributedString.accountImageAttachment(account: account))
        fullString.insert(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)]), at: 0)
        let addressString = NSAttributedString(string: " " + name + "\n\n",
                                               attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        let metaString = NSAttributedString(string: meta, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        fullString.append(addressString)
        fullString.append(metaString)
        metaTextView.textStorage?.setAttributedString(fullString)
        displayedAccountName = name
    }
    
    private func callCompletion(result: Decision) {
        if walletAccess.hasCurrentPresentation && review.isActive && decisionState == .reviewing {
            switch result {
            case .rejected: decisionState = .finished
            case .approved:
                decisionState = .authenticating
                titleLabel.stringValue = approveTitle
                okButton.title = Strings.ok
            }
            updateOkButtonState()
            completion(self, result)
        }
    }

    @discardableResult
    func resumeReview(after result: WalletAuthenticationResult) -> Bool {
        guard walletAccess.validateCurrentAccess(), !isRetiredForAccess, review.canRetryAuthentication,
              decisionState == .authenticating else { return false }
        switch result {
        case .failed, .interactionUnavailable:
            titleLabel.stringValue = Strings.failedToVerify
            okButton.title = Strings.tryAgain
        case .cancelled: break
        case .granted: return false
        }
        decisionState = .reviewing
        updateOkButtonState()
        return true
    }

    @IBAction func actionButtonTapped(_ sender: Any) {
        guard review.isActive, decisionState == .reviewing, walletAccess.beginAction() else { return }
        guard canApprove else { return }

        callCompletion(result: .approved(solanaCluster: selectedCluster))
    }
    
    @IBAction func cancelButtonTapped(_ sender: NSButton) {
        guard review.isActive, decisionState == .reviewing, walletAccess.beginAction() else { return }
        callCompletion(result: .rejected)
    }
    
}

extension ApproveViewController: NativeApprovalReviewTeardown {

    func invalidateNativeApprovalReview() {
        NotificationCenter.default.removeObserver(self, name: .walletsChanged, object: nil)
        NotificationCenter.default.removeObserver(self, name: .walletDisplayNamesChanged, object: nil)
        decisionState = .finished
        if isViewLoaded { updateOkButtonState() }
        localWindowCloseCompletion?()
        localWindowCloseCompletion = nil
    }

}

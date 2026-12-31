import AppKit
import WalletDomain
import WalletAuthority
import WalletNetworking

final class ApproveViewController: WalletAccessViewController, NativeWalletProtectedContent, WalletDialog {
    enum Decision {
        case rejected
        case approved(solanaCluster: Solana.Cluster?)
    }

    private enum DecisionState { case reviewing, authenticating, finished }

    let presentation = ApprovalPresentation()
    private let subject: ApprovalSubject
    private let account: WalletAccount
    private let walletId: String
    private let review: NativeApprovalReview
    private let solanaClusterOptions: SolanaClusterOptions?
    private var meta: String
    private var completion: ((ApproveViewController, Decision) -> Void)?
    private var decisionState = DecisionState.reviewing
    private var isRetiredForAccess = false
    var metadata = ApplicationServices.shared.metadata
    private var displayedAccountName: String?
    var localWindowCloseCompletion: (() -> Void)?

    private var canReview: Bool { !isRetiredForAccess && review.isActive && decisionState == .reviewing }
    private var canApprove: Bool { canReview && (solanaClusterOptions == nil || presentation.selectedCluster != nil) }

    init(subject: ApprovalSubject, meta: String, account: WalletAccount, walletId: String,
         solanaClusterOptions: SolanaClusterOptions? = nil, review: NativeApprovalReview, access: NativeWalletAccess,
         completion: @escaping (ApproveViewController, Decision) -> Void) {
        self.walletId = walletId
        self.review = review
        self.completion = completion
        self.subject = subject
        self.meta = meta
        self.account = account
        self.solanaClusterOptions = solanaClusterOptions
        super.init(access: access)
        presentation.title = subject.title
        presentation.selectedCluster = solanaClusterOptions?.suggestedCluster
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        hostWalletScreen(size: WalletWindowSize.message) {
            ApprovalScreen(presentation: presentation,
                           options: .message(solanaClusterOptions, select: { [weak self] in self?.selectCluster($0) }),
                           cancel: { [weak self] in self?.cancel() }, submit: { [weak self] in self?.submit() })
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        review.register(self)
        guard walletAccess.validateCurrentAccess(), review.isActive else { return }
        (presentation.details.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isRetiredForAccess, review.isActive,
                  viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedMeta), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateDisplayedMeta), name: .walletDisplayNamesChanged, object: nil)
        updateDisplayedMeta()
        updateActions()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !isRetiredForAccess else { return }
        presentation.origin.setApprovalOrigin(nativeApprovalPeer?.name)
        view.window?.delegate = nil
        view.window?.makeFirstResponder(view)
    }

    func retire() {
        isRetiredForAccess = true
        invalidateNativeApprovalReview()
        meta = ""
        displayedAccountName = nil
        presentation.clear()
    }

    func enableWaiting() {
        guard !isRetiredForAccess, subject == .approveTransaction else { return }
        presentation.isSending = true
        presentation.title = Strings.sendingTransaction
    }

    func selectCluster(_ cluster: Solana.Cluster?) {
        guard canReview, walletAccess.beginAction(), canReview, let solanaClusterOptions else { return }
        if let cluster, !solanaClusterOptions.clusters.contains(cluster) { return }
        presentation.selectedCluster = cluster
        updateActions()
    }

    private func updateActions() {
        presentation.canSubmit = canApprove
        presentation.canCancel = canReview
    }

    @objc private func updateDisplayedMeta() {
        guard !isRetiredForAccess, decisionState != .finished, review.isActive, walletAccess.validateCurrentAccess() else { return }
        let name = metadata.getAccountName(walletId: walletId, account: account) ?? account.croppedAddress
        guard name != displayedAccountName else { return }
        presentation.show(icon: .accountImageAttachment(account: account), name: name, address: account.address, message: meta)
        displayedAccountName = name
    }

    @discardableResult
    func resumeReview(after result: WalletAuthenticationResult) -> Bool {
        guard walletAccess.validateCurrentAccess(), !isRetiredForAccess, review.canRetryAuthentication,
              decisionState == .authenticating else { return false }
        switch result {
        case .failed, .interactionUnavailable:
            presentation.title = Strings.failedToVerify
            presentation.submitTitle = Strings.tryAgain
        case .cancelled: break
        case .granted: return false
        }
        presentation.attemptID &+= 1
        decisionState = .reviewing
        updateActions()
        return true
    }

    func submit() {
        guard canReview, walletAccess.beginAction(), walletAccess.hasCurrentPresentation, canApprove else { return }
        decisionState = .authenticating
        presentation.title = subject.title
        presentation.submitTitle = Strings.ok
        updateActions()
        completion?(self, .approved(solanaCluster: presentation.selectedCluster))
    }

    func cancel() {
        guard canReview, walletAccess.beginAction(), walletAccess.hasCurrentPresentation, canReview else { return }
        decisionState = .finished
        updateActions()
        completion?(self, .rejected)
    }
}

extension ApproveViewController: NativeApprovalReviewTeardown {
    func invalidateNativeApprovalReview() {
        NotificationCenter.default.removeObserver(self)
        decisionState = .finished
        completion = nil
        updateActions()
        let close = localWindowCloseCompletion
        localWindowCloseCompletion = nil
        close?()
    }
}

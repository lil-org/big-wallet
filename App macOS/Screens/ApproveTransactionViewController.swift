import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

class ApproveTransactionViewController: NSViewController, NativeWalletProtectedContent {

    let walletAccess: NativeWalletAccess

    init?(coder: NSCoder, access: NativeWalletAccess) {
        walletAccess = access
        super.init(coder: coder)
    }

    required init?(coder: NSCoder) { return nil }
    var authenticate: @MainActor (NSWindow?, WalletAuthenticationChallenge, NativeApprovalReview) async -> WalletAuthenticationResult = {
        await Window.authenticate(in: $0, reason: .sendTransaction, challenge: $1, review: $2)
    }
    private var isRetiredForAccess = false

    private enum SheetState {
        case idle
        case transactionEditor(NSWindow)
        case endingTransactionEditor(NSWindow, () -> Void)
    }
    
    @IBOutlet weak var infoTextViewBottomConstraint: NSLayoutConstraint!
    @IBOutlet weak var speedContainerStackView: NSStackView!
    
    @IBOutlet weak var titleLabel: NSTextField!
    @IBOutlet var metaTextView: NSTextView!
    @IBOutlet weak var okButton: NSButton!
    @IBOutlet weak var cancelButton: NSButton!
    @IBOutlet weak var editTransactionButton: NSButton!
    @IBOutlet weak var speedSlider: NSSlider!
    @IBOutlet weak var slowSpeedLabel: NSTextField!
    @IBOutlet weak var fastSpeedLabel: NSTextField!
    @IBOutlet weak var peerNameLabel: NSTextField!

    private let ethereum = ApplicationServices.shared.ethereum
    var priceService = ApplicationServices.shared.prices
    var sleepUntilPriceExpiry: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }

    struct ApprovedTransaction {
        let transaction: Transaction
        let authorization: WalletAuthenticationGrant
    }

    private struct ApprovalAttempt {
        let challenge: WalletAuthenticationChallenge
        let reservation: TransactionApprovalReservation
        let task: Task<Void, Never>
    }

    enum PrimaryAction: Equatable {
        case approve, retry, edit, unavailable

        var title: String {
            switch self {
            case .approve, .unavailable: Strings.ok
            case .retry: Strings.tryAgain
            case .edit: Strings.editFees
            }
        }
    }

    private var approvalAttempt: ApprovalAttempt?
    private var authenticationFailed = false
    private var balanceTask: Task<Void, Never>?
    private var priceTask: Task<Void, Never>?
    private var priceExpiry: (deadline: ContinuousClock.Instant, task: Task<Void, Never>)?
    private var coordinator: TransactionApprovalCoordinator!
    private var approvalSnapshot: TransactionApprovalSnapshot!
    private var resolvedNetwork: ResolvedEthereumNetwork!
    private var chain: EthereumNetwork { resolvedNetwork.network }
    private var completion: ((ApprovedTransaction?) -> Void)?
    private var account: WalletAccount!
    private var walletId: String!
    var metadata = ApplicationServices.shared.metadata
    private var balance: String?
    private var displayedGasSliderValue: Double?
    private var gasSliderInteractionStartValue: Double?
    private var gasSliderInteractionDidMove = false
    private var sheetState = SheetState.idle
    private var review: NativeApprovalReview!

    private var acceptsReview: Bool { walletAccess.hasCurrentPresentation && !isRetiredForAccess && review.isActive }

    private func validateReview() -> Bool { walletAccess.validateCurrentAccess() && acceptsReview }

    func retire() {
        isRetiredForAccess = true
        invalidateNativeApprovalReview()
        balance = nil
        if isViewLoaded { Window.clearText(in: view) }
    }

    private var transaction: Transaction {
        approvalSnapshot.transaction
    }
    
    static func with(
        transaction: Transaction, network: ResolvedEthereumNetwork, account: WalletAccount, walletId: String,
        review: NativeApprovalReview,
        access: NativeWalletAccess,
        operations: TransactionApprovalOperations = ApplicationServices.shared.ethereum.makePreparationOperations(),
        completion: @escaping (ApprovedTransaction?) -> Void
    ) -> ApproveTransactionViewController {
        let new = instantiate(ApproveTransactionViewController.self) { ApproveTransactionViewController(coder: $0, access: access) }
        new.walletId = walletId
        new.review = review
        new.account = account
        new.resolvedNetwork = network
        new.completion = completion
        new.coordinator = TransactionApprovalCoordinator(
            transaction: transaction,
            network: network.network,
            operations: operations
        )
        new.approvalSnapshot = new.coordinator.snapshot
        new.coordinator.onSnapshot = { [weak new] snapshot in
            new?.render(snapshot)
        }
        return new
    }

    func render(_ snapshot: TransactionApprovalSnapshot) {
        guard validateReview() else { return }
        let revealNotice = snapshot.notice != nil && snapshot.notice != approvalSnapshot.notice
        approvalSnapshot = snapshot
        updateInterface(revealNotice: revealNotice)
    }
    
    isolated deinit {
        approvalAttempt?.task.cancel()
        balanceTask?.cancel()
        priceTask?.cancel()
        priceExpiry?.task.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        review.register(self)
        guard validateReview() else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged), name: .walletsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(walletsChanged), name: .walletDisplayNamesChanged, object: nil)
        (metaTextView.enclosingScrollView?.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isRetiredForAccess, review.isActive,
                  viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }
        
        okButton.title = Strings.ok
        cancelButton.title = Strings.cancel
        okButton.setAccessibilityIdentifier("safari.approval.approve")
        cancelButton.setAccessibilityIdentifier("safari.approval.reject")
        
        let network = chain
        priceTask = Task { [weak self, priceService] in
            await priceService.updateIfNeeded(for: network)
            guard let self, !Task.isCancelled, validateReview() else { return }
            updateTextView()
        }
        speedSlider.isContinuous = true
        speedSlider.minValue = 0
        speedSlider.maxValue = GasSpeedConfiguration.maximumSliderPosition
        speedSlider.numberOfTickMarks = 3
        speedSlider.allowsTickMarkValuesOnly = false
        speedSlider.setAccessibilityLabel(Strings.priorityFee)
        speedSlider.setAccessibilityHelp(Strings.transactionSpeedHint)
        speedSlider.setAccessibilityIdentifier("transactionSpeedSlider")
        editTransactionButton.setAccessibilityLabel(Strings.editFees)
        editTransactionButton.setAccessibilityIdentifier(
            "editTransactionFeesButton"
        )
        editTransactionButton.toolTip = Strings.editFees
        _ = speedSlider.sendAction(on: [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        setSpeedConfigurationViews(enabled: false)
        updateInterface()
        coordinator.startPreparation(forceGasCheck: review.isRetryingReplacementTransaction)
        
        let address = account.address
        balanceTask = Task { [weak self, ethereum] in
            guard let balance = try? await ethereum.getBalance(network: network, address: address),
                  let self, !Task.isCancelled, validateReview() else { return }
            self.balance = network.balanceWithSymbol(balance)
            updateTextView()
        }
        
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard validateReview() else { return }
        updateRequester()
        view.window?.delegate = self
        view.window?.makeFirstResponder(view)
    }

    private func updateRequester() {
        let peer = nativeApprovalPeer
        peerNameLabel.setApprovalOrigin(peer?.name)
        peerNameLabel.superview?.isHidden = peer == nil
    }

    private func startApproval() {
        guard approvalAttempt == nil, acceptsReview,
              let window = view.window,
              let reservation = coordinator.reserveForPreflight() else { return }
        let coordinator = coordinator!
        let lifetime = review!
        guard case .approveTransaction(let action) = lifetime.action,
              let challenge = lifetime.makeTransactionAuthenticationChallenge(
                transaction: coordinator.snapshot.transaction,
                reviewedNetwork: action.resolvedNetwork
              ) else {
            coordinator.releaseReservation(reservation)
            return
        }
        authenticationFailed = false
        let authenticate = authenticate
        let task = Task { [weak self, weak window] in
            defer { challenge.invalidate() }
            guard self?.validateReview() == true, !Task.isCancelled else { return }
            let result = await authenticate(window, challenge, lifetime)
            guard let self, !Task.isCancelled, walletAccess.validateCurrentAccess(), lifetime.isActive,
                  approvalAttempt?.reservation == reservation else { return }
            defer {
                if approvalAttempt?.reservation == reservation {
                    approvalAttempt = nil
                    updateInterface()
                }
            }
            guard let authorization = result.grant else {
                switch result {
                case .failed, .interactionUnavailable: authenticationFailed = true
                default: break
                }
                coordinator.releaseReservation(reservation)
                return
            }
            let outcome = await coordinator.preflight(reservation)
            guard !Task.isCancelled, walletAccess.validateCurrentAccess(), lifetime.isActive,
                  approvalAttempt?.reservation == reservation else { return }
            if case .approved(let transaction) = outcome {
                approvalAttempt = nil
                complete(ApprovedTransaction(transaction: transaction, authorization: authorization))
            }
        }
        approvalAttempt = ApprovalAttempt(challenge: challenge, reservation: reservation, task: task)
        updateInterface()
    }

    private func cancelApproval() {
        let attempt = approvalAttempt
        approvalAttempt = nil
        attempt?.challenge.invalidate()
        attempt?.task.cancel()
    }

    private func complete(_ approval: ApprovedTransaction?) {
        guard acceptsReview, let completion else {
            approval?.authorization.invalidate()
            return
        }
        self.completion = nil
        cancelApproval()
        coordinator.invalidate()
        sheetState = .idle
        resetGasSliderInteraction()
        completion(approval)
    }

    static func primaryAction(for snapshot: TransactionApprovalSnapshot) -> PrimaryAction {
        if snapshot.canApprove { return .approve }
        if snapshot.canRetryPreparation { return .retry }
        if snapshot.notice != nil, snapshot.canEdit { return .edit }
        return .unavailable
    }

    private func endTransactionEditorSheet(
        completion: @escaping () -> Void = {}
    ) {
        guard case let .transactionEditor(editorWindow) = sheetState else {
            completion()
            return
        }

        sheetState = .endingTransactionEditor(editorWindow, completion)
        if let parent = editorWindow.sheetParent { parent.endSheet(editorWindow) }
        else { transactionEditorDidEnd(editorWindow) }
    }

    private func transactionEditorDidEnd(_ editorWindow: NSWindow) {
        guard validateReview() else {
            editorWindow.orderOut(nil)
            return
        }
        let completion: (() -> Void)?
        switch sheetState {
        case .endingTransactionEditor(let current, let afterDismissal) where current === editorWindow:
            completion = afterDismissal
        case .transactionEditor(let current) where current === editorWindow:
            completion = nil
        default:
            editorWindow.orderOut(nil)
            return
        }
        sheetState = .idle
        editorWindow.orderOut(nil)
        completion?()
    }
    
    private func updateInterface(revealNotice: Bool = false) {
        guard !isRetiredForAccess else { return }
        if !chain.isEthMainnet {
            speedContainerStackView.isHidden = true
            infoTextViewBottomConstraint.constant = 30
        }
        
        updateTextView(revealNotice: revealNotice)
        let primaryAction = Self.primaryAction(for: approvalSnapshot)
        titleLabel.stringValue = authenticationFailed ? Strings.failedToVerify : Strings.sendTransaction
        okButton.title = authenticationFailed && primaryAction == .approve ? Strings.tryAgain : primaryAction.title
        okButton.isEnabled = approvalAttempt == nil && primaryAction != .unavailable
        editTransactionButton.isEnabled = approvalAttempt == nil && approvalSnapshot.canEdit
        updateSpeedConfigurationState()
        updateSpeedAccessibilityDetail()
    }

    private var displayedText = (name: "", meta: "", balance: "")
    private lazy var accountImageAttachmentString = NSAttributedString.accountImageAttachment(account: account)

    @objc private func walletsChanged() {
        guard validateReview() else { return }
        updateTextView()
    }

    private func schedulePriceExpiry(at deadline: ContinuousClock.Instant?) {
        guard priceExpiry?.deadline != deadline else { return }
        priceExpiry?.task.cancel()
        priceExpiry = nil
        guard let deadline else { return }
        let task = Task { [weak self, sleepUntilPriceExpiry] in
            do { try await sleepUntilPriceExpiry(deadline) } catch { return }
            guard !Task.isCancelled, let self, validateReview() else { return }
            priceExpiry = nil
            updateTextView()
        }
        priceExpiry = (deadline, task)
    }
    
    private func updateTextView(revealNotice: Bool = false) {
        guard !isRetiredForAccess else { return }
        let quote = priceService.quote(for: chain)
        schedulePriceExpiry(at: quote?.expiresAt)
        let meta = Self.approvalDescription(
            transaction: transaction,
            network: resolvedNetwork,
            price: quote?.usd,
            notice: approvalSnapshot.notice
        )
        let balanceString = balance ?? ""
        let name = metadata.getAccountName(walletId: walletId, account: account) ?? account.croppedAddress
        let text = (name: name, meta: meta, balance: balanceString)
        guard displayedText != text else { return }
        
        let fullString = NSMutableAttributedString(attributedString: accountImageAttachmentString)
        fullString.insert(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)]), at: 0)
        let addressString = NSAttributedString(string: " " + name,
                                               attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        let balanceAttributedString = NSAttributedString(string: "\n" + balanceString + "\n\n",
                                               attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.tertiaryLabelColor])
        let metaString = NSAttributedString(string: meta,
                                            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        fullString.append(addressString)
        fullString.append(balanceAttributedString)
        let noticeStart = fullString.length
        fullString.append(metaString)
        metaTextView.textStorage?.setAttributedString(fullString)
        displayedText = text
        if revealNotice {
            metaTextView.scrollRangeToVisible(NSRange(location: noticeStart, length: 0))
        }
    }

    static func approvalDescription(
        transaction: Transaction,
        network: ResolvedEthereumNetwork,
        price: Double?,
        notice: TransactionReviewNotice? = nil
    ) -> String {
        let chain = network.network
        var result = [String]()
        if let notice {
            result.append([notice.title, notice.message].compactMap { $0 }.joined(separator: "\n"))
        }
        result.append("🌐 " + ApprovalTextSanitizer.networkLabel(chain))
        result.append("\(Strings.to): " + (transaction.to.isEmpty ? Strings.contractCreation : transaction.to))
        if let nonce = transaction.manualNonceDecimalString {
            result.append("\(Strings.customNonce): \(nonce)")
        }
        if let value = transaction.valueWithSymbol(
            network: network,
            price: price,
            withLabel: false
        ) {
            result.append(value)
        }

        result.append(
            contentsOf: transaction.feeSummaryLines(
                network: network,
                price: price
            )
        )

        if let interpretation = transaction.diplayDataInterpretation {
            result.append(interpretation)
        }
        return result.joined(separator: "\n\n")
    }
    
    private var isSpeedConfigurationEnabled: Bool {
        guard approvalAttempt == nil, approvalSnapshot.allowsMutation,
              chain.isEthMainnet,
              transaction.feeBasisBaseFeePerGas != nil,
              approvalSnapshot.hasGasSpeedInfo else {
            return false
        }
        guard transaction.preparedFee == nil else { return true }
        if case .automatic = transaction.feeIntent {
            return false
        }
        return true
    }

    private func updateSpeedConfigurationState() {
        guard chain.isEthMainnet else { return }
        let isEnabled = isSpeedConfigurationEnabled
        setSpeedConfigurationViews(enabled: isEnabled)
        if isEnabled {
            updateGasSliderValueIfNeeded()
        }
    }

    private func updateGasSliderValueIfNeeded() {
        guard gasSliderInteractionStartValue == nil,
              isSpeedConfigurationEnabled else { return }
        let sliderValue = approvalSnapshot.gasSliderPosition
        speedSlider.doubleValue = sliderValue
        displayedGasSliderValue = sliderValue
        updateSpeedAccessibilityDetail()
    }

    private func setSpeedConfigurationViews(enabled: Bool) {
        slowSpeedLabel.alphaValue = enabled ? 1 : 0.5
        fastSpeedLabel.alphaValue = enabled ? 1 : 0.5
        speedSlider.isEnabled = enabled
    }

    private func updateSpeedAccessibilityDetail() {
        guard chain.isEthMainnet else { return }
        let detail = !approvalSnapshot.hasGasSpeedInfo
            ? Strings.calculating.withEllipsis
            : speedAccessibilityDetail()
        speedSlider.setAccessibilityValueDescription(detail)
    }

    private func speedAccessibilityDetail() -> String {
        let priority = approvalSnapshot.speedPriorityFeePerGas
        guard let priority else { return Strings.calculating.withEllipsis }
        let fee = "\(priority.compactGwei()) \(Strings.gwei)"
        return Transaction.editableGwei(fromWei: priority).map {
            "\($0) \(Strings.gwei)"
        } ?? fee
    }
    
    @IBAction func editTransactionButtonTapped(_ sender: Any) {
        guard acceptsReview, walletAccess.beginAction() else { return }
        presentTransactionEditor()
    }

    private func presentTransactionEditor() {
        guard acceptsReview, approvalAttempt == nil, let snapshot = approvalSnapshot,
              snapshot.canEdit,
              case .idle = sheetState,
              let window = view.window else {
            return
        }
        let editTransactionView = EditTransactionView(
            initialTransaction: snapshot.transaction,
            chain: chain,
            suggestedNonce: snapshot.suggestedNonce,
            canResetNonce: snapshot.canResetNonce,
            suggestedFee: snapshot.latestWalletSuggestedFee,
            completion: { [weak self] edits in
                guard let self,
                      acceptsReview, walletAccess.beginAction() else { return }
                guard let edits else {
                    self.endTransactionEditorSheet()
                    return
                }
                guard self.approvalSnapshot.canEdit else {
                    self.endTransactionEditorSheet()
                    return
                }
                guard self.coordinator.apply(edits: edits) else {
                    self.endTransactionEditorSheet()
                    return
                }
                self.endTransactionEditorSheet { [weak self] in
                    guard let self, validateReview(),
                          self.approvalSnapshot.phase != .finished else {
                        return
                    }
                    self.updateInterface()
                    self.coordinator.startPreparation(
                        forceGasCheck: true
                    )
                }
            }
        )
        let editWindow = makeHostingWindow(content: editTransactionView)
        let editWindowHeight: CGFloat =
            snapshot.transaction.usesEIP1559Fees ? 260 : 195
        editWindow.setContentSize(
            NSSize(width: 300, height: editWindowHeight)
        )
        sheetState = .transactionEditor(editWindow)
        window.beginSheet(editWindow) { [weak self, weak editWindow] _ in
            guard let self, let editWindow else { return }
            transactionEditorDidEnd(editWindow)
        }
    }
    
    @IBAction func sliderValueChanged(_ sender: NSSlider) {
        guard validateReview() else { return }
        walletAccess.controller.recordContinuousInteraction()
        guard acceptsReview, approvalSnapshot.allowsMutation,
              approvalSnapshot.hasGasSpeedInfo else {
            finishGasSliderInteraction(cancelled: true)
            updateInterface()
            return
        }
        coordinator.beginSliderInteraction()

        let eventType = NSApp.currentEvent?.type
        if eventType == .leftMouseDown {
            let startValue = displayedGasSliderValue ?? sender.doubleValue
            gasSliderInteractionStartValue = startValue
            gasSliderInteractionDidMove =
                abs(sender.doubleValue - startValue) >= 0.001
            if gasSliderInteractionDidMove {
                coordinator.setFeeForSpeed(value: sender.doubleValue)
                updateInterface()
            }
            return
        }

        if eventType == .leftMouseDragged || eventType == .leftMouseUp {
            let startValue = gasSliderInteractionStartValue ?? displayedGasSliderValue ?? sender.doubleValue
            gasSliderInteractionStartValue = startValue
            if abs(sender.doubleValue - startValue) >= 0.001 {
                gasSliderInteractionDidMove = true
            }

            guard gasSliderInteractionDidMove else {
                if eventType == .leftMouseUp {
                    finishGasSliderInteraction(cancelled: false)
                    updateInterface()
                }
                return
            }

            coordinator.setFeeForSpeed(value: sender.doubleValue)
            if eventType == .leftMouseUp {
                finishGasSliderInteraction(
                    cancelled: false
                )
            }
            updateInterface()
            return
        }

        let value = sender.doubleValue
        if let displayedGasSliderValue,
           abs(value - displayedGasSliderValue) < 0.001 {
            sender.doubleValue = displayedGasSliderValue
            finishGasSliderInteraction(
                cancelled: false
            )
            updateInterface()
            return
        }
        coordinator.setFeeForSpeed(value: value)
        finishGasSliderInteraction(
            cancelled: false
        )
        updateInterface()
    }

    private func finishGasSliderInteraction(cancelled: Bool) {
        coordinator.endSliderInteraction(cancelled: cancelled)
        resetGasSliderInteraction()
    }

    private func resetGasSliderInteraction() {
        gasSliderInteractionStartValue = nil
        gasSliderInteractionDidMove = false
    }

    @IBAction func actionButtonTapped(_ sender: Any) {
        guard acceptsReview, walletAccess.beginAction() else { return }
        guard acceptsReview, approvalAttempt == nil else { return }
        switch Self.primaryAction(for: approvalSnapshot) {
        case .approve: startApproval()
        case .retry: coordinator.retryPreparation()
        case .edit: presentTransactionEditor()
        case .unavailable: okButton.isEnabled = false
        }
    }

    @IBAction func cancelButtonTapped(_ sender: NSButton) {
        guard acceptsReview, walletAccess.beginAction() else { return }
        complete(nil)
    }
    
}

extension ApproveTransactionViewController:
    NativeApprovalReviewTeardown {

    func invalidateNativeApprovalReview() {
        NotificationCenter.default.removeObserver(self, name: .walletsChanged, object: nil)
        NotificationCenter.default.removeObserver(self, name: .walletDisplayNamesChanged, object: nil)
        balanceTask?.cancel()
        priceTask?.cancel()
        priceExpiry?.task.cancel()
        priceExpiry = nil
        cancelApproval()
        sheetState = .idle
        resetGasSliderInteraction()
        coordinator.onSnapshot = { _ in }
        completion = nil
        coordinator.invalidate()
        endAllSheets()
    }

}

extension ApproveTransactionViewController: NSWindowDelegate {

    func windowDidResignKey(_ notification: Notification) {
        guard validateReview() else { return }
        guard gasSliderInteractionStartValue != nil else { return }
        guard approvalSnapshot.allowsMutation else {
            finishGasSliderInteraction(
                cancelled: true
            )
            updateInterface()
            return
        }
        finishGasSliderInteraction(
            cancelled: false
        )
        updateInterface()
    }

    
}

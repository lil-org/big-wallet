import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

final class ApproveTransactionViewController: WalletAccessViewController, NativeWalletProtectedContent, WalletDialog {
    @MainActor
    struct Services {
        let operations: TransactionApprovalOperations
        let getBalance: @Sendable (EthereumNetwork, String) async throws -> BigUInt?
        let prices: PriceService
    }

    typealias Authentication = @MainActor (NSWindow?, WalletAuthenticationChallenge, NativeApprovalReview) async -> WalletAuthenticationResult

    init(action: SendTransactionAction, review: NativeApprovalReview, access: NativeWalletAccess, names: AccountNames,
         services: Services, authenticate: @escaping Authentication,
         completion: @escaping (ApprovedTransaction?) -> Void) {
        self.names = names
        self.services = services
        self.authenticate = authenticate
        self.completion = completion
        self.action = action
        self.review = review
        let coordinator = TransactionApprovalCoordinator(action: action, operations: services.operations)
        self.coordinator = coordinator
        approvalSnapshot = coordinator.snapshot
        super.init(access: access)
        coordinator.onSnapshot = { [weak self] snapshot in self?.render(snapshot) }
    }

    required init?(coder: NSCoder) { return nil }
    private let authenticate: Authentication
    private let services: Services
    private let names: AccountNames
    private var isRetiredForAccess = false

    private enum SheetState {
        case idle
        case transactionEditor(NSWindow)
        case endingTransactionEditor(NSWindow, () -> Void)
    }

    let presentation = ApprovalPresentation()
    private let speedSlider = NSSlider()

    var sleepUntilPriceExpiry: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }

    struct ApprovedTransaction {
        let transaction: PreflightedTransaction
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
    private let coordinator: TransactionApprovalCoordinator
    private var approvalSnapshot: TransactionApprovalSnapshot
    private let action: SendTransactionAction
    private let review: NativeApprovalReview
    private var chain: EthereumNetwork { action.chain }
    private var completion: ((ApprovedTransaction?) -> Void)?
    private var balance: String?
    private var displayedGasSliderValue: Double?
    private var gasSliderInteractionStartValue: Double?
    private var gasSliderInteractionDidMove = false
    private var sheetState = SheetState.idle

    private var acceptsReview: Bool { walletAccess.hasCurrentPresentation && !isRetiredForAccess && review.isActive }

    private func validateReview() -> Bool { walletAccess.validateCurrentAccess() && acceptsReview }

    func retire() {
        isRetiredForAccess = true
        invalidateNativeApprovalReview()
        balance = nil
        displayedText = ("", "", "")
        presentation.clear()
    }

    private var transaction: TransactionDraft {
        approvalSnapshot.transaction
    }

    override func loadView() {
        hostWalletScreen(size: WalletWindowSize.transaction) {
            ApprovalScreen(presentation: presentation,
                           options: .transaction(chain.isEthMainnet ? speedSlider : nil, edit: { [weak self] in self?.editFees() }),
                           cancel: { [weak self] in self?.cancel() }, submit: { [weak self] in self?.submit() })
        }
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
        (presentation.details.verticalScroller as? WalletActivityScroller)?.accessibilityInteraction = { [weak self] in
            guard let self, !isRetiredForAccess, review.isActive,
                  viewIfLoaded?.window?.contentViewController === self else { return false }
            return walletAccess.beginAction()
        }

        let network = chain
        priceTask = Task { [weak self, priceService = services.prices] in
            await priceService.updateIfNeeded(for: network)
            guard let self, !Task.isCancelled, validateReview() else { return }
            updateTextView()
        }
        speedSlider.controlSize = .mini
        speedSlider.target = self
        speedSlider.action = #selector(sliderValueChanged(_:))
        speedSlider.isContinuous = true
        speedSlider.minValue = 0
        speedSlider.maxValue = GasSpeedConfiguration.maximumSliderPosition
        speedSlider.numberOfTickMarks = 3
        speedSlider.allowsTickMarkValuesOnly = false
        speedSlider.setAccessibilityLabel(Strings.priorityFee)
        speedSlider.setAccessibilityHelp(Strings.transactionSpeedHint)
        speedSlider.setAccessibilityIdentifier("transactionSpeedSlider")
        _ = speedSlider.sendAction(on: [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        setSpeedConfigurationViews(enabled: false)
        updateInterface()
        coordinator.startPreparation(forceGasCheck: review.isRetryingReplacementTransaction)

        let address = action.account.address
        balanceTask = Task { [weak self, getBalance = services.getBalance] in
            guard let balance = try? await getBalance(network, address),
                  let self, !Task.isCancelled, validateReview() else { return }
            self.balance = network.amountWithSymbol(balance)
            updateTextView()
        }

    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard validateReview() else { return }
        presentation.origin.setApprovalOrigin(nativeApprovalPeer?.name)
        view.window?.delegate = self
        view.window?.makeFirstResponder(view)
    }

    private func startApproval() {
        guard approvalAttempt == nil, acceptsReview,
              let window = view.window,
              let reservation = coordinator.reserveForPreflight() else { return }
        guard let challenge = review.makeTransactionAuthenticationChallenge(transaction: reservation.review) else {
            coordinator.releaseReservation(reservation)
            return
        }
        authenticationFailed = false
        let authenticate = authenticate
        let task = Task { [weak self, weak window, review] in
            defer { challenge.invalidate() }
            guard self?.validateReview() == true, !Task.isCancelled else { return }
            let result = await authenticate(window, challenge, review)
            guard let self, !Task.isCancelled, walletAccess.validateCurrentAccess(), review.isActive,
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
            guard !Task.isCancelled, walletAccess.validateCurrentAccess(), review.isActive,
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
        updateTextView(revealNotice: revealNotice)
        let primaryAction = Self.primaryAction(for: approvalSnapshot)
        presentation.attemptID = approvalSnapshot.attemptID
        presentation.title = authenticationFailed ? Strings.failedToVerify : Strings.sendTransaction
        presentation.submitTitle = authenticationFailed && primaryAction == .approve ? Strings.tryAgain : primaryAction.title
        presentation.canSubmit = approvalAttempt == nil && primaryAction != .unavailable
        presentation.canEditFees = approvalAttempt == nil && approvalSnapshot.canEdit
        updateSpeedConfigurationState()
        updateSpeedAccessibilityDetail()
    }

    private var displayedText = (name: "", meta: "", balance: "")
    private lazy var accountImageAttachmentString = NSAttributedString.accountImageAttachment(account: action.account)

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
        let quote = services.prices.quote(for: chain)
        schedulePriceExpiry(at: quote?.expiresAt)
        let meta = Self.approvalDescription(
            transaction: transaction,
            network: action.resolvedNetwork,
            price: quote?.usd,
            notice: approvalSnapshot.notice
        )
        let balanceString = balance ?? ""
        let name = names.label(for: action.account, walletID: action.walletId)
        let text = (name: name, meta: meta, balance: balanceString)
        guard displayedText != text else { return }

        presentation.show(icon: accountImageAttachmentString, name: name, address: action.account.address,
                          balance: balance, message: meta, revealNotice: revealNotice)
        displayedText = text
    }

    static func approvalDescription(
        transaction: TransactionDraft,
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

        if let interpretation = transaction.displayDataInterpretation {
            result.append("\n" + interpretation)
        }
        return result.joined(separator: "\n")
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
        presentation.canAdjustSpeed = enabled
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
        return "\(priority.gwei) \(Strings.gwei)"
    }

    func editFees() {
        guard acceptsReview, walletAccess.beginAction() else { return }
        presentTransactionEditor()
    }

    private func presentTransactionEditor() {
        let snapshot = approvalSnapshot
        guard acceptsReview, approvalAttempt == nil, snapshot.canEdit,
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

    @objc private func sliderValueChanged(_ sender: NSSlider) {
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

    func submit() {
        guard acceptsReview, walletAccess.beginAction() else { return }
        guard acceptsReview, approvalAttempt == nil else { return }
        switch Self.primaryAction(for: approvalSnapshot) {
        case .approve: startApproval()
        case .retry: coordinator.retryPreparation()
        case .edit: presentTransactionEditor()
        case .unavailable: presentation.canSubmit = false
        }
    }

    func cancel() {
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
        presentation.canSubmit = false
        presentation.canCancel = false
        presentation.canEditFees = false
        setSpeedConfigurationViews(enabled: false)
        coordinator.onSnapshot = { _ in }
        completion = nil
        coordinator.invalidate()
        if isViewLoaded { endAllSheets() }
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

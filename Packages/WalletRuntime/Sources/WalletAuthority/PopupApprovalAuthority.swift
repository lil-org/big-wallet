import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

@MainActor
final class PopupRequestSession {

    private enum Draft {
        case selection(PopupReviewSnapshot.Selection)
        case transaction(PopupTransactionSession)
        case none
    }

    private enum Lifecycle {
        case review(feedback: AuthorityMessages.Key?)
        case claiming
        case working(feedback: AuthorityMessages.Key?)
        case authenticating(feedback: AuthorityMessages.Key?)
        case error(message: AuthorityMessages.Key)
    }

    let reviewCatalog: WalletReviewCatalog?
    private(set) var reviewedNetworks: PopupNetworkCatalog?
    private var draft: Draft
    private var approvalReview: ApprovalReview
    private var lifecycle: Lifecycle
    private(set) var reviewToken = UUID()
    private(set) var presentationRevision: UInt64 = 0

    var binding: ExtensionBridge.RequestBinding { approvalReview.binding }
    var handle: RequestHandle { binding.handle }
    var request: SafariRequest { binding.request }
    var preparedAction: DappRequestAction { approvalReview.action }
    var selectionDraft: PopupReviewSnapshot.Selection? {
        guard case .selection(let selection) = draft else { return nil }
        return selection
    }
    var transaction: PopupTransactionSession? {
        guard case .transaction(let transaction) = draft else { return nil }
        return transaction
    }

    init(
        intent: BoundApprovalIntent,
        reviewCatalog: WalletReviewCatalog? = nil,
        transactionApprovalOperations: TransactionApprovalOperations,
        monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        hooks: AuthorityExecutionHooks = .none
    ) {
        switch intent.action {
        case .approveTransaction(let action):
            draft = .transaction(PopupTransactionSession(action: action, operations: transactionApprovalOperations, monotonicClock: monotonicClock))
        case .selectAccount(let action), .switchAccount(let action):
            draft = .selection(.init(selectedAccounts: action.selectedAccounts, network: action.network))
        case .approveMessage, .addEthereumChain:
            draft = .none
        }
        approvalReview = ApprovalReview(intent: intent, hooks: hooks)
        self.reviewCatalog = reviewCatalog
        lifecycle = .review(feedback: nil)
    }

    func acceptAccounts(_ selection: DappApprovalDecision.AccountSelection, approvedAt: Date) -> ReviewConsent? {
        guard case .working = lifecycle else { return nil }
        return approvalReview.acceptAccounts(selection: selection, approvedAt: approvedAt)
    }

    func acceptMessage(cluster: Solana.Cluster?, approvedAt: Date) -> ReviewConsent? {
        guard case .working = lifecycle else { return nil }
        return approvalReview.acceptMessage(cluster: cluster, approvedAt: approvedAt)
    }

    func acceptTransaction(_ execution: DappApprovalDecision.TransactionExecution, approvedAt: Date) -> ReviewConsent? {
        guard case .working = lifecycle else { return nil }
        return approvalReview.acceptTransaction(execution: execution, approvedAt: approvedAt)
    }

    func acceptAddEthereumChain(approvedAt: Date) -> ReviewConsent? {
        guard case .working = lifecycle else { return nil }
        return approvalReview.acceptAddEthereumChain(approvedAt: approvedAt)
    }

    func invalidate() {
        approvalReview.invalidate()
        transaction?.invalidate()
    }

    private func renewApprovalReview() {
        approvalReview.invalidate()
        approvalReview = approvalReview.renewed()
    }

    var publicPresentation: PopupAuthorityState.Content {
        switch lifecycle {
        case .review(let feedback):
            return .review(PopupReviewSnapshot(
                reviewToken: reviewToken,
                content: reviewContent,
                reviewCatalog: reviewCatalog,
                feedback: feedback
            ))
        case .claiming, .working:
            return .working
        case .authenticating:
            return .authenticating
        case .error(let message):
            return .error(message: message, actions: [.retry, .reject])
        }
    }

    private var reviewContent: PopupReviewSnapshot.Content {
        switch (approvalReview.action, draft) {
        case (.selectAccount(let action), .selection(let selection)):
            return .selectAccount(action: action, draft: selection)
        case (.switchAccount(let action), .selection(let selection)):
            return .switchAccount(action: action, draft: selection)
        case (.approveMessage(let action), .none):
            return .approveMessage(action)
        case (.approveTransaction(let action), .transaction(let transaction)):
            return .approveTransaction(action: action, transaction: .init(snapshot: transaction.snapshot, balance: transaction.balance))
        case (.addEthereumChain(let action), .none):
            return .addEthereumChain(action)
        default:
            preconditionFailure("Popup draft must match the bound approval intent")
        }
    }

    var hasActiveClaim: Bool {
        switch lifecycle {
        case .working, .authenticating:
            return true
        case .review, .claiming, .error:
            return false
        }
    }

    var feedback: AuthorityMessages.Key? {
        switch lifecycle {
        case .review(let feedback):
            return feedback
        case .working(let feedback), .authenticating(let feedback):
            return feedback
        case .error(let message):
            return message
        case .claiming:
            return nil
        }
    }

    func setFeedback(_ message: AuthorityMessages.Key) {
        switch lifecycle {
        case .review:
            lifecycle = .review(feedback: message)
        case .working:
            lifecycle = .working(feedback: message)
        case .authenticating:
            lifecycle = .authenticating(feedback: message)
        case .error:
            lifecycle = .error(message: message)
        case .claiming:
            break
        }
    }

    @discardableResult
    func setSelection(accounts: Set<SpecificWalletAccount>, network: EthereumNetwork?) -> Bool {
        guard case .review = lifecycle else { return false }
        guard case .selection = draft else { return false }
        draft = .selection(.init(selectedAccounts: accounts, network: network))
        return true
    }

    func recordNetworks(_ networks: PopupNetworkCatalog) {
        if let reviewedNetworks, reviewedNetworks != networks { rotateReviewToken() }
        reviewedNetworks = networks
    }

    var canBeginApproval: Bool {
        if case .review = lifecycle { return true }
        return false
    }

    func beginApproval() -> UUID? {
        guard case .review = lifecycle else { return nil }
        lifecycle = .claiming
        reviewToken = UUID()
        return reviewToken
    }

    func isCurrent(_ token: UUID) -> Bool {
        return reviewToken == token
    }

    func acceptClaim(token: UUID) -> Bool {
        guard case .claiming = lifecycle, isCurrent(token) else { return false }
        lifecycle = .working(feedback: nil)
        return true
    }

    func beginAuthentication(token: UUID) -> Bool {
        guard case .working(let feedback) = lifecycle,
              isCurrent(token) else {
            return false
        }
        lifecycle = .authenticating(feedback: feedback)
        return true
    }

    func finishAuthentication(token: UUID) -> Bool {
        guard case .authenticating(let feedback) = lifecycle,
              isCurrent(token) else {
            return false
        }
        lifecycle = .working(feedback: feedback)
        return true
    }

    func returnToReview(token: UUID, binding: ExtensionBridge.RequestBinding? = nil, expectedReplacementNonce: ReplacementNonce? = nil) -> Bool {
        guard isCurrent(token) else { return false }
        if let binding {
            guard let fresh = approvalReview.renewed(binding: binding, expectedReplacementNonce: expectedReplacementNonce) else { return false }
            approvalReview.invalidate()
            approvalReview = fresh
        } else {
            renewApprovalReview()
        }
        reviewToken = UUID()
        lifecycle = .review(feedback: feedback)
        return true
    }

    func fail(_ message: AuthorityMessages.Key, token: UUID? = nil) {
        guard token.map(isCurrent) ?? true else { return }
        lifecycle = .error(message: message)
    }

    func rotateReviewToken() {
        presentationRevision &+= 1
        guard case .review = lifecycle else { return }
        renewApprovalReview()
        reviewToken = UUID()
    }

}

@MainActor
public final class PopupApprovalAuthority {

    private enum AuthenticationOutcome: Sendable {
        case unlocked(catalog: WalletReviewCatalog, preparation: WalletSigningPreparation)
        case authenticationCancelled
        case rejected(ImmediateResolution)
        case abandoned(feedback: AuthorityMessages.Key?)
    }

    private enum PreparationStop: Equatable, Sendable {
        case notAccepted, authenticationCancelled, feeCorrectionRequired, preflightExpired
    }

    private enum ActiveSessionResult {
        case available(PopupRequestSession)
        case immediateResponse(ImmediateResponsePersistence.State)
        case absent
        case secureSetupRequired
        case unavailable
    }

    private enum ApprovalStateResult {
        case state(PopupAuthorityState)
        case superseded
        case unavailable
    }

    private final class ImmediateResponsePersistence {
        enum State {
            case working, failed
        }

        var state: State = .working
    }

    private enum RequestEntry {
        case session(PopupRequestSession)
        case immediateResponse(ImmediateResponsePersistence)
        case awaitingReviewAfterPreflightExpiry

        var session: PopupRequestSession? {
            guard case .session(let session) = self else { return nil }
            return session
        }
    }

    private let store: PopupRequestStore
    private let requestProcessor: DappRequestProcessing
    private let walletEnvironment: PopupWalletEnvironment
    private let transactionApprovalOperations: TransactionApprovalOperations
    private let loadsTransactionContext: Bool
    private let loadTransactionContext: @MainActor @Sendable (SendTransactionAction) async -> String?
    private let messages: AuthorityMessages
    private let hooks: AuthorityExecutionHooks
    private let invalidateNetworkCache: () -> Void
    private let loadNetworkCatalog: @MainActor @Sendable () async -> PopupNetworkCatalog?
    private let approvalNetworkResolver: @MainActor (Int) async -> ApprovalNetworkResolution
    private let customDefinitionResult: @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult
    private let clock: @MainActor @Sendable () -> Date
    private let monotonicClock: @Sendable () -> ContinuousClock.Instant
    private let durableApprovalExecutor: DurableApprovalExecutor
    private let approvalSubjectTitle: @MainActor @Sendable (ApprovalSubject) -> String
    private var entries = [RequestHandle: RequestEntry]()

    init(
        store: PopupRequestStore,
        walletEnvironment: PopupWalletEnvironment,
        loadsTransactionContext: Bool,
        transactionApprovalOperations: TransactionApprovalOperations,
        invalidateNetworkCache: @escaping () -> Void = {
            CustomNetworkCache.shared.invalidate()
        },
        loadNetworkCatalog: @escaping @MainActor @Sendable () async -> PopupNetworkCatalog?,
        approvalNetworkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution,
        executionEnvironment: DurableApprovalExecutor.Environment,
        approvalSubjectTitle: @escaping @MainActor @Sendable (ApprovalSubject) -> String,
        customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult,
        messages: AuthorityMessages,
        loadTransactionContext: @escaping @MainActor @Sendable (SendTransactionAction) async -> String? = { _ in nil }
    ) {
        self.store = store
        requestProcessor = executionEnvironment.requestProcessor
        self.walletEnvironment = walletEnvironment
        self.transactionApprovalOperations = transactionApprovalOperations
        self.loadsTransactionContext = loadsTransactionContext
        self.loadTransactionContext = loadTransactionContext
        self.messages = messages
        hooks = executionEnvironment.hooks
        self.invalidateNetworkCache = invalidateNetworkCache
        self.loadNetworkCatalog = loadNetworkCatalog
        self.approvalNetworkResolver = approvalNetworkResolver
        self.customDefinitionResult = customDefinitionResult
        clock = executionEnvironment.clock
        monotonicClock = executionEnvironment.monotonicClock
        durableApprovalExecutor = DurableApprovalExecutor(
            store: store,
            environment: executionEnvironment
        )
        self.approvalSubjectTitle = approvalSubjectTitle
    }

    public func dispatch(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> PopupAuthorityResponse {
        await AuthorityExecutionHooks.$current.withValue(hooks) {
            await dispatchScoped(request: request, profileIdentifier: profileIdentifier)
        }
    }

    private func dispatchScoped(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> PopupAuthorityResponse {
        guard case .popup(let command) = request.command else {
            return .command(status: .ignored, state: nil)
        }
        if case .getPendingRequests(let current) = command {
            let tracked = current.map { RequestHandle(id: $0.id, token: $0.token, profileIdentifier: profileIdentifier) }
            return await pendingRequestsResponse(profileIdentifier: profileIdentifier, tracking: tracked)
        }
        guard let handle = handle(for: request, profileIdentifier: profileIdentifier) else {
            return .command(status: .ignored, state: nil)
        }
        switch command {
        case .getApprovalState:
            return await commandResponse(for: .ok(), handle: handle)
        case .retryApproval:
            return await commandResponse(for: .ok(), handle: handle, retry: true)
        case .getPendingRequests:
            preconditionFailure()
        case .rejectRequest:
            let outcome = await reject(request: request, profileIdentifier: profileIdentifier)
            return await rejectionResponse(for: outcome, handle: handle)
        case .approveRequest, .setTransactionSpeed,
             .applyTransactionEdits, .retryTransaction:
            let outcome = await performCommand(
                command,
                request: request,
                profileIdentifier: profileIdentifier
            )
            return await commandResponse(for: outcome, handle: handle)
        }
    }

    private func rejectionResponse(for outcome: PopupCommandStatus, handle: RequestHandle) async -> PopupAuthorityResponse {
        if case .unavailable = outcome { return .command(status: .unavailable, state: nil) }
        switch await store.load(handle: handle) {
        case .missing:
            discardEntry(handle: handle)
            return .command(status: outcome, state: PopupAuthorityState(id: handle.id, content: .missing))
        case .unavailable:
            return .command(status: .unavailable, state: nil)
        case .found(let snapshot):
            if snapshot.phase == .responded {
                discardEntry(handle: handle)
                return .command(status: outcome, state: PopupAuthorityState(id: handle.id, content: .missing))
            }
            return .command(status: outcome, state: PopupAuthorityState(id: handle.id, content: .working))
        }
    }

    private func commandResponse(
        for outcome: PopupCommandStatus,
        handle: RequestHandle,
        retry: Bool = false
    ) async -> PopupAuthorityResponse {
        if case .unavailable = outcome {
            return .command(status: .unavailable, state: nil)
        }
        var canReloadSupersededState = true
        while true {
            let loaded: ApprovalStateResult
            switch await store.load(handle: handle) {
            case .found(let snapshot):
                if retry, canReloadSupersededState, case .queued(_, .unowned) = snapshot.state {
                    switch entries[handle] {
                    case .session(let session):
                        if case .error = session.publicPresentation {
                            discardSession(handle: handle)
                        }
                    case .immediateResponse(let persistence) where persistence.state == .failed:
                        discardEntry(handle: handle)
                    default:
                        break
                    }
                }
                loaded = await approvalState(snapshot: snapshot)
            case .missing:
                loaded = .state(PopupAuthorityState(id: handle.id, content: .missing))
            case .unavailable:
                loaded = .unavailable
            }
            switch loaded {
            case .state(let state):
                return .command(status: outcome, state: state)
            case .unavailable:
                return .command(status: .unavailable, state: nil)
            case .superseded:
                if canReloadSupersededState {
                    canReloadSupersededState = false
                    continue
                }
                return .command(status: outcome, state: PopupAuthorityState(id: handle.id, content: .working))
            }
        }
    }

    private func performCommand(
        _ command: InternalSafariRequest.PopupCommand,
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> PopupCommandStatus {
        switch command {
        case .approveRequest(_, let payload):
            return await approve(
                request: request,
                profileIdentifier: profileIdentifier,
                payload: payload
            )
        case .rejectRequest:
            return await reject(request: request, profileIdentifier: profileIdentifier)
        case .setTransactionSpeed, .applyTransactionEdits, .retryTransaction:
            let snapshot: ExtensionBridge.Snapshot
            switch await self.snapshot(for: request, profileIdentifier: profileIdentifier) {
            case .found(let value): snapshot = value
            case .missing: return .ignored
            case .unavailable: return .unavailable
            }
            guard let session = entries[snapshot.handle]?.session,
                  reviewToken(for: request) == session.reviewToken,
                  canMutateTransaction(snapshot: snapshot, session: session) else {
                return .ignored
            }
            switch command {
            case .setTransactionSpeed(_, let payload):
                guard payload.value.isFinite else { return .ignored }
                return setTransactionSpeed(session: session, payload: payload)
            case .applyTransactionEdits(_, let payload):
                return applyTransactionEdits(session: session, payload: payload)
            case .retryTransaction:
                return session.transaction?.retryPreparation() == true ? .ok() : .ignored
            default:
                preconditionFailure()
            }
        case .getPendingRequests, .getApprovalState, .retryApproval:
            preconditionFailure()
        }
    }

    private func handle(
        for request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) -> RequestHandle? {
        guard let requestToken = request.requestToken else { return nil }
        return RequestHandle(
            id: request.id,
            requestToken: requestToken,
            profileIdentifier: profileIdentifier
        )
    }

    private func snapshot(
        for request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> ExtensionBridge.SnapshotResult {
        guard let handle = handle(for: request, profileIdentifier: profileIdentifier) else {
            return .missing
        }
        return await store.load(handle: handle)
    }

    private func reviewToken(for request: InternalSafariRequest) -> UUID? {
        guard case .popup(let command) = request.command else { return nil }
        return command.identity?.reviewToken
    }

    private func refreshWalletsAndNetworks() async -> WalletReviewCatalog? {
        invalidateNetworkCache()
        return await walletEnvironment.currentReviewCatalog()
    }

    private func pendingRequestsResponse(
        profileIdentifier: UUID?,
        tracking handle: RequestHandle?
    ) async -> PopupAuthorityResponse {
        let availableEntries: [RequestHandle: ExtensionBridge.QueueEntry]
        let deferred: Set<RequestHandle>
        switch await store.list(profileIdentifier: profileIdentifier) {
        case .available(let queue):
            availableEntries = queue
            deferred = []
        case .partial(let queue, let handles):
            availableEntries = queue
            deferred = handles
        case .unavailable: return .queueUnavailable
        }
        let queue = availableEntries.values.sorted {
            $0.createdAt == $1.createdAt
                ? $0.sequence < $1.sequence
                : $0.createdAt < $1.createdAt
        }
        let staleHandles = entries.compactMap { handle, entry -> RequestHandle? in
            guard handle.profileIdentifier == profileIdentifier,
                  availableEntries[handle] == nil, !deferred.contains(handle),
                  entry.session?.hasActiveClaim != true else { return nil }
            return handle
        }
        staleHandles.forEach { discardEntry(handle: $0) }

        var first: ExtensionBridge.QueueEntry?
        var pendingCount = 0
        var currentReviewPending = false
        var completedResponses = [ExtensionBridge.QueueEntry]()
        for item in queue {
            switch item.phase {
            case .queued, .approving:
                pendingCount += 1
                if first == nil { first = item }
                if item.handle == handle { currentReviewPending = true }
            case .responded:
                discardEntry(handle: item.handle)
                completedResponses.append(item)
            }
        }
        return .queue(current: currentReviewPending ? nil : first, pendingCount: pendingCount,
                      currentReviewPending: currentReviewPending, completed: completedResponses)
    }

    private func ensureSession(
        snapshot: ExtensionBridge.Snapshot
    ) async -> ActiveSessionResult {
        guard !snapshot.isQueuedForNativeApproval else {
            discardEntry(handle: snapshot.handle)
            return .absent
        }
        if let session = entries[snapshot.handle]?.session {
            if snapshot.phase == .approving &&
                !session.hasActiveClaim {
                return .absent
            }
            if snapshot.phase == .queued, session.canBeginApproval, session.binding != snapshot.requestBinding {
                discardSession(handle: snapshot.handle)
                return await ensureSession(snapshot: snapshot)
            }
            if snapshot.phase == .queued,
               session.canBeginApproval,
               let reviewedAccess = session.reviewCatalog {
                let currentAccess = await walletEnvironment.currentReviewCatalog()
                guard !Task.isCancelled, entries[snapshot.handle]?.session === session,
                      session.canBeginApproval else { return .unavailable }
                guard let currentAccess else {
                    discardSession(handle: snapshot.handle)
                    return .secureSetupRequired
                }
                if currentAccess.identity != reviewedAccess.identity ||
                    currentAccess.orderedAccounts != reviewedAccess.orderedAccounts {
                    discardSession(handle: snapshot.handle)
                    return await ensureSession(snapshot: snapshot)
                }
            }
            return .available(session)
        }
        guard case .queued(_, .unowned) = snapshot.state,
              let binding = snapshot.requestBinding else { return .absent }
        if case .immediateResponse(let persistence) = entries[snapshot.handle] {
            return .immediateResponse(persistence.state)
        }
        let prepared = await requestProcessor.prepare(
            binding,
            loadingCatalog: walletEnvironment.currentReviewCatalog
        )
        let refreshedCatalog: WalletReviewCatalog?
        if case .prepared(_, let catalog) = prepared, catalog != nil {
            refreshedCatalog = await walletEnvironment.currentReviewCatalog()
        } else {
            refreshedCatalog = nil
        }
        guard !Task.isCancelled else { return .unavailable }
        let current: ExtensionBridge.Snapshot
        switch await store.load(handle: snapshot.handle) {
        case .found(let value): current = value
        case .missing: return .absent
        case .unavailable: return .unavailable
        }
        guard !Task.isCancelled else { return .unavailable }
        guard case .queued(_, .unowned) = current.state,
              current.requestBinding == binding else { return .absent }
        let feedback: AuthorityMessages.Key?
        switch entries[snapshot.handle] {
        case .awaitingReviewAfterPreflightExpiry: feedback = .preflightExpired
        case nil: feedback = nil
        default: return await ensureSession(snapshot: current)
        }
        guard case .prepared(let preparation, let preparedCatalog) = prepared else { return .secureSetupRequired }
        if let preparedCatalog {
            guard let catalog = refreshedCatalog else { return .secureSetupRequired }
            guard catalog.identity == preparedCatalog.identity,
                  catalog.orderedAccounts == preparedCatalog.orderedAccounts else { return .unavailable }
        }
        switch preparation {
        case .needsCatalog, .unavailable:
            return .unavailable
        case .immediate(let response):
            persistImmediateResponse(response, binding: binding)
            return .immediateResponse(.working)
        case .approval(let intent):
            guard intent.binding == binding else { return .absent }
            let session = PopupRequestSession(
                intent: intent,
                reviewCatalog: preparedCatalog,
                transactionApprovalOperations: transactionApprovalOperations,
                monotonicClock: monotonicClock,
                hooks: hooks
            )
            if let feedback { session.setFeedback(feedback) }
            entries[snapshot.handle] = .session(session)
            if case .approveTransaction(let action) = session.preparedAction,
               let transaction = session.transaction {
                setupTransaction(transaction, for: session, action: action)
            }
            return .available(session)
        }
    }

    private func persistImmediateResponse(
        _ response: ImmediateResolution,
        binding: ExtensionBridge.RequestBinding
    ) {
        let handle = binding.handle
        let persistence = ImmediateResponsePersistence()
        entries[handle] = .immediateResponse(persistence)
        Task { [weak self, store] in
            let result = await store.completeImmediate(handle: handle, expectedBinding: binding, resolution: response)
            guard let self,
                  case .immediateResponse(let current) = entries[handle],
                  current === persistence else { return }
            switch result {
            case .persisted, .ownershipLost:
                discardEntry(handle: handle)
            case .retryablePersistenceFailure:
                persistence.state = .failed
            }
        }
    }

    private func activeSession(
        snapshot: ExtensionBridge.Snapshot
    ) async -> ActiveSessionResult {
        guard snapshot.phase != .responded else { return .absent }
        return await ensureSession(snapshot: snapshot)
    }

    private func discardSession(handle: RequestHandle) {
        guard case .session = entries[handle] else { return }
        discardEntry(handle: handle)
    }

    private func discardEntry(handle: RequestHandle) {
        entries.removeValue(forKey: handle)?.session?.invalidate()
    }

    private func canMutateTransaction(
        snapshot: ExtensionBridge.Snapshot,
        session: PopupRequestSession
    ) -> Bool {
        guard case .queued(_, .unowned) = snapshot.state else { return false }
        return snapshot.requestBinding == session.binding &&
            session.handle == snapshot.handle &&
            session.canBeginApproval
    }

    private func approvalState(
        snapshot: ExtensionBridge.Snapshot
    ) async -> ApprovalStateResult {
        let handle = snapshot.handle
        if snapshot.phase == .responded {
            discardEntry(handle: handle)
            return .state(PopupAuthorityState(id: handle.id, content: .missing))
        }
        if snapshot.isQueuedForNativeApproval {
            discardEntry(handle: handle)
            return .state(PopupAuthorityState(id: handle.id, content: .working))
        }
        let sessionWasCached = entries[handle]?.session != nil
        let activeSession = await activeSession(snapshot: snapshot)
        guard case .available(let session) = activeSession else {
            if case .unavailable = activeSession {
                return .state(PopupAuthorityState(id: handle.id,
                    content: .error(message: .failedToLoad, actions: [.retry, .reject])))
            }
            if case .secureSetupRequired = activeSession {
                return .state(PopupAuthorityState(id: handle.id,
                    content: .error(message: .secureApprovalSetupRequired, actions: [.retry, .reject])))
            }
            if case .immediateResponse(let persistenceState) = activeSession {
                if persistenceState == .failed {
                    return .state(PopupAuthorityState(id: handle.id,
                        content: .error(message: .failedToLoad, actions: [.retry])))
                }
                return .state(PopupAuthorityState(id: handle.id, content: .working))
            }
            if snapshot.phase == .approving {
                return .state(PopupAuthorityState(id: handle.id, content: .working))
            }
            switch await store.load(handle: handle) {
            case .found(let current) where current.phase == .responded:
                discardEntry(handle: handle)
            case .found, .missing:
                break
            case .unavailable:
                return .unavailable
            }
            return .state(PopupAuthorityState(id: handle.id, content: .missing))
        }
        var presentation = session.publicPresentation
        if case .review(let review) = presentation, review.canSelectEthereumNetwork {
            let revision = session.presentationRevision
            if sessionWasCached { invalidateNetworkCache() }
            let networks = await loadNetworkCatalog()
            guard !Task.isCancelled else { return .unavailable }
            guard entries[handle]?.session === session,
                  session.reviewToken == review.reviewToken, session.presentationRevision == revision,
                  session.canBeginApproval else { return .superseded }
            guard let networks else { return .unavailable }
            let catalog = await walletEnvironment.currentReviewCatalog()
            guard !Task.isCancelled else { return .unavailable }
            guard entries[handle]?.session === session,
                  session.reviewToken == review.reviewToken, session.presentationRevision == revision,
                  session.canBeginApproval else { return .superseded }
            guard let catalog else {
                discardSession(handle: handle)
                return .unavailable
            }
            guard let reviewedCatalog = session.reviewCatalog,
                  catalog.identity == reviewedCatalog.identity,
                  catalog.orderedAccounts == reviewedCatalog.orderedAccounts,
                  catalog.knownAccounts == reviewedCatalog.knownAccounts else {
                discardSession(handle: handle)
                return .superseded
            }
            let authorityIsCurrent = await store.authorityIsCurrent(handle: handle)
            guard !Task.isCancelled else { return .unavailable }
            let current: ExtensionBridge.Snapshot
            switch await store.load(handle: handle) {
            case .found(let snapshot): current = snapshot
            case .missing: return Task.isCancelled ? .unavailable : .superseded
            case .unavailable: return .unavailable
            }
            guard !Task.isCancelled else { return .unavailable }
            guard case .queued(_, .unowned) = current.state else { return .superseded }
            guard current.requestBinding == session.binding else {
                if entries[handle]?.session === session { discardSession(handle: handle) }
                return .superseded
            }
            guard entries[handle]?.session === session,
                  session.reviewToken == review.reviewToken, session.presentationRevision == revision,
                  session.canBeginApproval else { return .superseded }
            guard authorityIsCurrent else { return .unavailable }
            session.recordNetworks(networks)
            guard case .review(let currentReview) = session.publicPresentation else { return .superseded }
            presentation = .review(.init(reviewToken: currentReview.reviewToken, content: currentReview.content,
                reviewCatalog: currentReview.reviewCatalog, feedback: currentReview.feedback, networkCatalog: networks))
        }
        let transactionMutationAllowed = canMutateTransaction(
            snapshot: snapshot,
            session: session
        )
        return .state(PopupAuthorityState(id: handle.id,
            content: presentation,
            transactionMutationAllowed: transactionMutationAllowed))
    }

    private func approve(
        request: InternalSafariRequest,
        profileIdentifier: UUID?,
        payload: InternalSafariRequest.ApprovalPayload
    ) async -> PopupCommandStatus {
        let snapshot: ExtensionBridge.Snapshot
        switch await self.snapshot(for: request, profileIdentifier: profileIdentifier) {
        case .found(let value): snapshot = value
        case .missing: return .ignored
        case .unavailable: return .unavailable
        }
        guard snapshot.phase != .responded,
              case .available(let session) = await activeSession(snapshot: snapshot),
              reviewToken(for: request) == session.reviewToken,
              session.canBeginApproval else {
            return .ignored
        }
        let authorityIsCurrent = await store.authorityIsCurrent(handle: snapshot.handle)
        guard entries[snapshot.handle]?.session === session,
              reviewToken(for: request) == session.reviewToken,
              session.canBeginApproval else {
            return .ignored
        }
        guard authorityIsCurrent else { return .unavailable }
        switch session.preparedAction {
        case .selectAccount(let selectAction), .switchAccount(let selectAction):
            guard let selectedAccounts = payload.selectedAccounts,
                  let selectionDraft = session.selectionDraft else {
                return .ignored
            }
            return await approveAccountSelection(
                session: session,
                action: selectAction,
                draft: selectionDraft,
                selectedAccounts: selectedAccounts,
                chainId: payload.chainId
            ) ? .ok() : .ignored
        case .approveMessage(let signAction):
            guard await approveMessageSigning(
                session: session,
                action: signAction,
                cluster: payload.cluster
            ) else { return .ignored }
        case .approveTransaction:
            guard session.transaction?.snapshot.canApprove == true else {
                return .ignored
            }
            guard await runSigningApproval(
                session: session,
                cluster: nil
            ) else { return .ignored }
        case .addEthereumChain:
            let accepted = await runClaimedApproval(for: session) { _, _ in
                guard let consent = session.acceptAddEthereumChain(approvedAt: self.clock()) else {
                    return .stopped(.notAccepted)
                }
                return .ready(consent: consent, signing: nil)
            }
            guard accepted else { return .ignored }
        }
        return .ok()
    }

    private func approveAccountSelection(
        session: PopupRequestSession,
        action: SelectAccountAction,
        draft: PopupReviewSnapshot.Selection,
        selectedAccounts: [Int],
        chainId: String?
    ) async -> Bool {
        guard let reviewedCatalog = session.reviewCatalog else {
            return false
        }
        var accounts = [WalletAccountDescriptor]()
        for index in selectedAccounts {
            guard reviewedCatalog.orderedAccounts.indices.contains(index) else {
                session.setFeedback(.somethingWentWrong)
                return true
            }
            let selected = reviewedCatalog.orderedAccounts[index]
            accounts.append(WalletAccountDescriptor(walletID: selected.walletId, account: selected.account))
        }
        let reviewedNetwork: EthereumNetwork?
        if accounts.contains(where: { $0.coin == .ethereum }) {
            guard let chainID = chainId ?? draft.network?.chainIdHexString,
                  let network = session.reviewedNetworks?.networks.first(where: { $0.chainIdHexString == chainID }) else {
                session.setFeedback(.somethingWentWrong)
                return true
            }
            reviewedNetwork = network
        } else {
            reviewedNetwork = nil
        }
        let selection = DappApprovalDecision.AccountSelection(accounts: accounts, ethereumNetwork: reviewedNetwork)
        guard let resolvedAccounts = DappApprovalValidator.resolveSelectionAccounts(
            action: action,
            selection: selection,
            accounts: reviewedCatalog.orderedAccounts
        ) else {
            session.setFeedback(.somethingWentWrong)
            return true
        }
        if let reviewedNetwork {
            let token = session.reviewToken
            let revision = session.presentationRevision
            let resolution = await approvalNetworkResolver(reviewedNetwork.chainId)
            guard !Task.isCancelled, isCurrent(session, token: token),
                  session.presentationRevision == revision, session.canBeginApproval else { return false }
            let currentCatalog = await walletEnvironment.currentReviewCatalog()
            guard !Task.isCancelled, isCurrent(session, token: token),
                  session.presentationRevision == revision, session.canBeginApproval,
                  let currentCatalog, currentCatalog.identity == reviewedCatalog.identity,
                  currentCatalog.orderedAccounts == reviewedCatalog.orderedAccounts,
                  currentCatalog.knownAccounts == reviewedCatalog.knownAccounts else { return false }
            guard await store.authorityIsCurrent(handle: session.handle),
                  case .found(let current) = await store.load(handle: session.handle),
                  case .queued(_, .unowned) = current.state,
                  current.requestBinding == session.binding,
                  !Task.isCancelled, isCurrent(session, token: token),
                  session.presentationRevision == revision, session.canBeginApproval else { return false }
            if case .resolved(let resolved) = resolution, !selection.matches(resolved.network, for: action) {
                discardSession(handle: session.handle)
                return false
            }
        }
        session.setSelection(accounts: Set(resolvedAccounts), network: reviewedNetwork)
        return await runClaimedApproval(for: session) { _, _ in
            guard let consent = session.acceptAccounts(selection, approvedAt: self.clock()) else {
                return .stopped(.notAccepted)
            }
            return .ready(consent: consent, signing: nil)
        }
    }

    private func approveMessageSigning(
        session: PopupRequestSession,
        action: SignMessageAction,
        cluster: Solana.Cluster?
    ) async -> Bool {
        guard DappApprovalValidator.resolveMessagePayload(action.payload, cluster: cluster, endpoints: action.solanaEndpoints) != nil else {
            session.setFeedback(.somethingWentWrong)
            return true
        }
        return await runSigningApproval(
            session: session,
            cluster: cluster
        )
    }

    private func runSigningApproval(
        session: PopupRequestSession,
        cluster: Solana.Cluster?
    ) async -> Bool {
        let reason: String
        let approvedAccount: WalletAccountDescriptor
        let transactionSession: PopupTransactionSession?
        let action = session.preparedAction
        switch action {
        case .approveMessage(let message):
            reason = approvalSubjectTitle(message.subject)
            approvedAccount = WalletAccountDescriptor(walletID: message.walletId, account: message.account)
            transactionSession = nil
        case .approveTransaction(let transactionAction):
            guard let transaction = session.transaction else { return false }
            reason = messages[.sendTransaction]
            approvedAccount = WalletAccountDescriptor(walletID: transactionAction.walletId, account: transactionAction.account)
            transactionSession = transaction
        case .selectAccount, .switchAccount, .addEthereumChain:
            return false
        }
        return await runClaimedApproval(for: session) { context, token in
            let executionDeadline = context.executionDeadline
            let scope = WalletSigningScope(
                handle: context.handle,
                approvedAccount: approvedAccount,
                signingDeadline: executionDeadline
            )
            let transactionReservation = transactionSession?.reserveForPreflight()
            if transactionSession != nil && transactionReservation == nil {
                return .abandon
            }
            let authentication = await self.authenticateClaimedSession(
                session: session,
                token: token,
                reason: reason,
                scope: scope,
                context: context
            )
            guard case .unlocked(let catalog, let preparation) = authentication else {
                if let transactionSession, let transactionReservation {
                    transactionSession.releaseReservation(transactionReservation)
                }
                switch authentication {
                case .authenticationCancelled:
                    return .stopped(.authenticationCancelled, discardPopupNonce: true)
                case .rejected(let resolution):
                    return .rejected(resolution)
                case .abandoned(let feedback):
                    if let feedback, self.isCurrent(session, token: token) {
                        session.setFeedback(feedback)
                    }
                case .unlocked:
                    break
                }
                return .abandon
            }
            var untransferredPreparation: WalletSigningPreparation? = preparation
            defer { untransferredPreparation?.invalidate() }
            let transactionExecution: DappApprovalDecision.TransactionExecution?
            if let transactionSession, let transactionReservation,
               case .approveTransaction(let reviewedAction) = action {
                let preflight = await context.runBeforeDeadline(onStop: {
                    preparation.invalidate()
                    transactionSession.invalidate()
                }) {
                    await transactionSession.preflight(transactionReservation)
                }
                guard case .value(let preflight) = preflight else { return .abandon }
                switch preflight {
                case .approved(let transaction):
                    guard let execution = DappApprovalDecision.TransactionExecution(
                        transaction,
                        reviewedNetwork: reviewedAction.resolvedNetwork,
                        approvedAccount: approvedAccount
                    ) else { return .abandon }
                    transactionExecution = execution
                case .reviewRequired:
                    return .stopped(.feeCorrectionRequired)
                case .invalidated:
                    return .abandon
                }
            } else {
                transactionExecution = nil
            }
            guard case .value(let access) = await context.runBeforeDeadline(operation: {
                await self.validateSigningAccess(for: session, token: token, catalog: catalog, preparation: preparation)
            }) else { return .abandon }
            switch access {
            case .unlocked:
                break
            case .rejected(let resolution):
                return .rejected(resolution)
            case .authenticationCancelled, .abandoned:
                return .abandon
            }
            let consent: ReviewConsent?
            if let transactionExecution {
                guard let deadline = transactionExecution.preflightDeadline, self.monotonicClock() < deadline else {
                    return .stopped(.preflightExpired)
                }
                consent = session.acceptTransaction(transactionExecution, approvedAt: self.clock())
            } else {
                consent = session.acceptMessage(cluster: cluster, approvedAt: self.clock())
            }
            guard let consent else { return .abandon }
            untransferredPreparation = nil
            return .ready(consent: consent, signing: preparation)
        }
    }

    private func validateSigningAccess(
        for session: PopupRequestSession,
        token: UUID,
        catalog: WalletReviewCatalog,
        preparation: WalletSigningPreparation
    ) async -> AuthenticationOutcome {
        guard !Task.isCancelled, isCurrent(session, token: token) else { return .abandoned(feedback: nil) }
        let currentCatalog = await walletEnvironment.currentApprovalCatalog()
        guard !Task.isCancelled, isCurrent(session, token: token),
              clock() < preparation.scope.signingDeadline else { return .abandoned(feedback: nil) }
        let authorityIsCurrent = await store.authorityIsCurrent(handle: session.handle)
        guard !Task.isCancelled, isCurrent(session, token: token), authorityIsCurrent,
              clock() < preparation.scope.signingDeadline else { return .abandoned(feedback: nil) }
        if let failure = signingAccountFailure(
            preparation.approvedAccount, request: session.request,
            catalog: currentCatalog
        ) { return failure }
        guard session.reviewCatalog?.identity == catalog.identity,
              await awaitBackgroundOperation({ preparation.validateCurrent() }) == true,
              !Task.isCancelled, isCurrent(session, token: token),
              clock() < preparation.scope.signingDeadline else {
            return .abandoned(feedback: nil)
        }
        return .unlocked(catalog: catalog, preparation: preparation)
    }

    private func signingAccountFailure(
        _ account: WalletAccountDescriptor,
        request: SafariRequest,
        catalog: WalletReviewCatalog?
    ) -> AuthenticationOutcome? {
        guard let catalog else { return .abandoned(feedback: nil) }
        switch DappApprovalResolver.signingAccountResolution(account, request: request, catalog: catalog) {
        case .immediate(let resolution): return .rejected(resolution)
        case .reviewRequired: return .abandoned(feedback: .somethingWentWrong)
        case nil: return nil
        case .approved, .abandon: return .abandoned(feedback: nil)
        }
    }

    private func runClaimedApproval(
        for session: PopupRequestSession,
        prepare: @MainActor (DurableApprovalExecutor.ClaimContext, UUID) async -> DurableApprovalExecutor.Preparation<PreparationStop>
    ) async -> Bool {
        let presentationRevision = session.presentationRevision
        let transactionReview: ExtensionBridge.TransactionNonceReview?
        if case .approveTransaction(let action) = session.preparedAction {
            guard let transaction = session.transaction?.snapshot.transaction,
                  let execution = DappApprovalDecision.TransactionExecution(transaction, reviewedNetwork: action.resolvedNetwork,
                    approvedAccount: .init(walletID: action.walletId, account: action.account)) else { return false }
            let digest = execution.nonceIsAutomatic ? nil : session.reviewCatalog.flatMap(ReplacementNonce.catalogDigest)
            transactionReview = (session.binding, execution, digest)
        } else {
            transactionReview = nil
        }
        guard let token = session.beginApproval() else { return false }
        switch await store.claim(handle: session.handle, transactionReview: transactionReview) {
        case .claimed(let claim):
            let outcome = await durableApprovalExecutor.execute(claim: claim, prepare: { context in
                guard session.binding == claim.binding, self.isCurrent(session, token: token),
                      session.acceptClaim(token: token) else {
                    return .stopped(PreparationStop.notAccepted)
                }
                guard session.presentationRevision == presentationRevision else {
                    return .stopped(.notAccepted)
                }
                return await prepare(context, token)
            }, resolve: { consent in
                await DappApprovalResolver.resolve(
                    consent,
                    refreshWalletCatalog: { await self.walletEnvironment.currentApprovalCatalog() },
                    networkResolver: self.approvalNetworkResolver,
                    customDefinitionResult: self.customDefinitionResult,
                    isCurrent: { self.isCurrent(session, token: token) }
                )
            })
            return await finishExecution(outcome, for: session, token: token, claim: claim)
        case .executing, .responded, .missing:
            if entries[session.handle]?.session === session {
                discardSession(handle: session.handle)
            }
        case .unavailable:
            if isCurrent(session, token: token) {
                session.invalidate()
                session.fail(.failedToLoad, token: token)
            }
        }
        return false
    }

    private func authenticateClaimedSession(
        session: PopupRequestSession,
        token: UUID,
        reason: String,
        scope: WalletSigningScope,
        context: DurableApprovalExecutor.ClaimContext
    ) async -> AuthenticationOutcome {
        guard session.beginAuthentication(token: token) else { return .abandoned(feedback: nil) }
        let result = await context.runBeforeDeadline(discardValue: { outcome in
            if case .unlocked(_, let preparation) = outcome { preparation.invalidate() }
        }) {
            await self.authenticate(session: session, token: token, reason: reason, scope: scope)
        }
        let outcome: AuthenticationOutcome
        switch result {
        case .value(let value): outcome = value
        case .stopped: outcome = .abandoned(feedback: nil)
        }
        guard !Task.isCancelled, isCurrent(session, token: token),
              session.finishAuthentication(token: token) else {
            if case .unlocked(_, let preparation) = outcome {
                preparation.invalidate()
            }
            return .abandoned(feedback: nil)
        }
        return outcome
    }

    private func authenticate(
        session: PopupRequestSession,
        token: UUID,
        reason: String,
        scope: WalletSigningScope
    ) async -> AuthenticationOutcome {
        let unlocked = await walletEnvironment.unlock(reason, scope)
        guard !Task.isCancelled, isCurrent(session, token: token), clock() < scope.signingDeadline else {
            if case .unlocked(_, let preparation) = unlocked { preparation.invalidate() }
            return .abandoned(feedback: nil)
        }
        switch unlocked {
        case .canceled:
            return Task.isCancelled ? .abandoned(feedback: nil) : .authenticationCancelled
        case .unavailable:
            let catalog = await walletEnvironment.currentApprovalCatalog()
            guard !Task.isCancelled, isCurrent(session, token: token), clock() < scope.signingDeadline else {
                return .abandoned(feedback: nil)
            }
            if let failure = signingAccountFailure(
                scope.approvedAccount, request: session.request,
                catalog: catalog
            ) { return failure }
            return .abandoned(feedback: .somethingWentWrong)
        case .unlocked(let catalog, let preparation):
            if let failure = signingAccountFailure(
                scope.approvedAccount, request: session.request, catalog: catalog
            ) {
                preparation.invalidate()
                return failure
            }
            guard let reviewedIdentity = session.reviewCatalog?.identity,
                  catalog.identity == reviewedIdentity,
                  preparation.scope == scope,
                  await awaitBackgroundOperation({ preparation.validateCurrent() }) == true,
                  !Task.isCancelled, isCurrent(session, token: token), clock() < scope.signingDeadline else {
                preparation.invalidate()
                return .abandoned(feedback: nil)
            }
            return .unlocked(catalog: catalog, preparation: preparation)
        }
    }

    private func reject(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> PopupCommandStatus {
        let snapshot: ExtensionBridge.Snapshot
        switch await self.snapshot(for: request, profileIdentifier: profileIdentifier) {
        case .found(let value): snapshot = value
        case .missing: return .ignored
        case .unavailable: return .unavailable
        }
        guard snapshot.phase == .queued else {
            return .ignored
        }
        switch await store.reject(handle: snapshot.handle) {
        case .persisted:
            discardEntry(handle: snapshot.handle)
            return .ok()
        case .ownershipLost:
            return .ignored
        case .retryablePersistenceFailure:
            return .unavailable
        }
    }

    private func finishExecution(
        _ outcome: DurableApprovalExecutor.ExecutionOutcome<PreparationStop>,
        for session: PopupRequestSession,
        token: UUID,
        claim: ExtensionBridge.ApprovalClaim
    ) async -> Bool {
        let accepted: Bool
        let persistenceFailed: Bool
        switch outcome {
        case .finished(.persisted):
            if entries[session.handle]?.session === session {
                discardSession(handle: session.handle)
            }
            return true
        case .finished(.preflightExpired), .preparationStopped(.preflightExpired, .persisted):
            if isCurrent(session, token: token) {
                discardSession(handle: session.handle)
                entries[session.handle] = .awaitingReviewAfterPreflightExpiry
            }
            return true
        case .finished(.nonceConflict):
            guard isCurrent(session, token: token) else { return true }
            session.invalidate()
            session.fail(.nonceConflict, token: token)
            return true
        case .finished(let result):
            accepted = true
            persistenceFailed = result == .retryablePersistenceFailure
        case .preparationStopped(let reason, let release):
            accepted = reason != .notAccepted
            let expectedNonce = reason == .authenticationCancelled
                ? claim.replacementNonceAfterAuthenticationCancellation
                : claim.replacementNonceOnAbandon
            if release == .persisted,
               reason == .feeCorrectionRequired || reason == .authenticationCancelled,
               await restoreReview(session: session, token: token, reason: reason, expectedReplacementNonce: expectedNonce) { return accepted }
            persistenceFailed = release == .retryablePersistenceFailure
        }
        guard isCurrent(session, token: token) else { return accepted }
        if persistenceFailed { session.setFeedback(.failedToLoad) }
        let feedback = session.feedback ?? .approvalInterrupted
        session.invalidate()
        session.fail(feedback, token: token)
        return accepted
    }

    private func restoreReview(
        session: PopupRequestSession,
        token: UUID,
        reason: PreparationStop,
        expectedReplacementNonce: ReplacementNonce?
    ) async -> Bool {
        guard !Task.isCancelled, isCurrent(session, token: token) else { return false }
        let refreshedCatalog = await refreshWalletsAndNetworks()
        guard !Task.isCancelled, isCurrent(session, token: token),
              case .found(let snapshot) = await store.load(handle: session.handle),
              case .queued(_, .unowned) = snapshot.state,
              await store.authorityIsCurrent(handle: session.handle),
              !Task.isCancelled, isCurrent(session, token: token) else { return false }
        guard let binding = snapshot.requestBinding, session.binding.matchesRequestAndAuthority(binding),
              binding.replacementNonce == expectedReplacementNonce else {
            guard reason == .authenticationCancelled else { return false }
            discardSession(handle: session.handle)
            return true
        }
        func rebuildCancelledReview() -> Bool {
            guard reason == .authenticationCancelled else { return false }
            discardSession(handle: session.handle)
            return true
        }
        guard let catalog = refreshedCatalog,
              let account = session.preparedAction.signingAccount else { return false }
        guard catalog.identity == session.reviewCatalog?.identity else {
            return rebuildCancelledReview()
        }
        switch catalog.availability(of: account) {
        case .available:
            break
        case .removed:
            return rebuildCancelledReview()
        case .unavailable:
            return false
        }
        switch session.preparedAction {
        case .approveTransaction(let action):
            let latestCatalog = await walletEnvironment.currentReviewCatalog()
            guard !Task.isCancelled, isCurrent(session, token: token), let latestCatalog else { return false }
            guard latestCatalog.identity == catalog.identity,
                  latestCatalog.orderedAccounts == catalog.orderedAccounts,
                  latestCatalog.knownAccounts == catalog.knownAccounts else {
                return rebuildCancelledReview()
            }
            guard await store.authorityIsCurrent(handle: session.handle),
                  case .found(let latest) = await store.load(handle: session.handle),
                  case .queued(_, .unowned) = latest.state,
                  latest.requestBinding == binding,
                  !Task.isCancelled, isCurrent(session, token: token) else { return false }
            let resolution = await approvalNetworkResolver(action.chain.chainId)
            guard !Task.isCancelled, isCurrent(session, token: token) else { return false }
            switch resolution {
            case .resolved(let network):
                guard let reviewedIdentity = DappApprovalDecision.NetworkIdentity(action.resolvedNetwork),
                      DappApprovalDecision.NetworkIdentity(network) == reviewedIdentity else {
                    return rebuildCancelledReview()
                }
            case .missing:
                return rebuildCancelledReview()
            case .repairRequired, .catalogOwnedButUnavailable:
                discardSession(handle: session.handle)
                return true
            case .unavailable:
                return false
            }
            if reason == .authenticationCancelled,
               session.transaction?.snapshot.canApprove != true { return false }
        case .approveMessage where reason == .authenticationCancelled:
            break
        default:
            return false
        }
        guard !Task.isCancelled, isCurrent(session, token: token) else { return false }
        return session.returnToReview(token: token, binding: binding, expectedReplacementNonce: expectedReplacementNonce)
    }

    private func isCurrent(
        _ session: PopupRequestSession,
        token: UUID
    ) -> Bool {
        return entries[session.handle]?.session === session &&
            session.isCurrent(token)
    }

    private func setupTransaction(
        _ transactionSession: PopupTransactionSession,
        for session: PopupRequestSession,
        action: SendTransactionAction
    ) {
        transactionSession.onChange = { [weak self, weak session] in
            guard let self,
                  let session,
                  entries[session.handle]?.session === session else { return }
            session.rotateReviewToken()
        }
        transactionSession.start(forceGasCheck: session.binding.replacementNonce != nil && action.transaction.nonce != nil)
        guard loadsTransactionContext else { return }
        let load = loadTransactionContext
        transactionSession.loadContext { await load(action) }
    }

    private func setTransactionSpeed(
        session: PopupRequestSession,
        payload: InternalSafariRequest.TransactionSpeedPayload
    ) -> PopupCommandStatus {
        guard let transactionSession = session.transaction else {
            return .ignored
        }
        transactionSession.setSpeed(payload)
        return .ok()
    }

    private func applyTransactionEdits(
        session: PopupRequestSession,
        payload: InternalSafariRequest.TransactionEditsPayload
    ) -> PopupCommandStatus {
        guard case .approveTransaction(let action) = session.preparedAction,
              let transactionSession = session.transaction else {
            return .ignored
        }
        guard transactionSession.applyEdits(payload, chain: action.chain) else {
            return .ok(editsError: true)
        }
        return .ok()
    }

}

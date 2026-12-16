import WalletDomain
// ∅ 2026 lil org

import Foundation
import Synchronization

final class NativeApprovalDeadline: Sendable {
    private struct Limits: Sendable {
        var wall: Date
        var elapsed: ContinuousClock.Instant
        var storedElapsed: ContinuousClock.Instant
    }

    private let limits: Mutex<Limits>
    private let now: @Sendable () -> Date
    private let instant: @Sendable () -> ContinuousClock.Instant

    init(requestDeadline: Date? = nil, now: @escaping @Sendable () -> Date,
         instant: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
        self.instant = instant
        let start = instant()
        let date = now()
        let wall = requestDeadline ?? date.addingTimeInterval(ExtensionBridge.requestTTL)
        let lifetime = min(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew,
                           max(0, wall.timeIntervalSince(date)))
        let elapsed = start + .seconds(lifetime)
        limits = Mutex(Limits(wall: wall, elapsed: elapsed, storedElapsed: elapsed))
    }

    func observe(wall: Date, elapsed: ContinuousClock.Instant?) {
        let start = instant()
        let date = now()
        limits.withLock {
            $0.wall = min($0.wall, wall)
            let remaining = min(ExtensionBridge.requestTTL, max(0, $0.wall.timeIntervalSince(date)))
            $0.storedElapsed = min($0.storedElapsed, elapsed ?? start + .seconds(remaining))
            $0.elapsed = min($0.elapsed, $0.storedElapsed)
        }
    }

    var remaining: TimeInterval {
        let sample = instant()
        let date = now()
        return limits.withLock {
            let seconds = max(0, $0.wall.timeIntervalSince(date))
            if seconds < ($0.elapsed - sample) / Duration.seconds(1) {
                $0.elapsed = sample + .seconds(seconds)
            }
            return ($0.elapsed - sample) / Duration.seconds(1)
        }
    }

    var needsExpiryPersistence: Bool {
        let sample = instant()
        return limits.withLock { $0.elapsed <= sample && sample < $0.storedElapsed }
    }
}

@MainActor
public protocol NativeApprovalReviewTeardown: AnyObject {
    func invalidateNativeApprovalReview()
}

@MainActor
public final class NativeApprovalReview {
    private struct Participant {
        weak var value: (any NativeApprovalReviewTeardown)?
    }

    let approval: ApprovalReview
    private let authorityID: UUID
    private let clock: @Sendable () -> Date
    private let deadline: NativeApprovalDeadline
    private let authenticationScope = UUID()
    private let access: WalletAccessSession?
    private let receipt: NativeDeliveryReceipt?
    private let finalize: @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result
    private var authenticationChallenge: WalletAuthenticationChallenge?
    public private(set) var isActive = true
    private var participants = [ObjectIdentifier: Participant]()

    public var request: SafariRequest { approval.request }
    public var handle: RequestHandle { approval.binding.handle }
    public var action: DappRequestAction { approval.action }
    public var isRetryingReplacementTransaction: Bool {
        guard case .approveTransaction(let transfer) = action else { return false }
        return approval.binding.replacementNonce != nil && transfer.transaction.nonce != nil
    }

    init(intent: BoundApprovalIntent, authorityID: UUID = UUID(), clock: @escaping @Sendable () -> Date = Date.init,
         monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, hooks: AuthorityExecutionHooks = .none,
         access: WalletAccessSession? = nil, receipt: NativeDeliveryReceipt? = nil,
         deadline: NativeApprovalDeadline? = nil,
         finalize: @escaping @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result = { _ in .pending }) {
        self.access = access
        self.receipt = receipt
        self.finalize = finalize
        self.authorityID = authorityID
        self.clock = clock
        self.deadline = deadline ?? NativeApprovalDeadline(requestDeadline: intent.binding.request.admissionDeadline,
                                                          now: clock, instant: monotonicClock)
        approval = ApprovalReview(intent: intent, hooks: hooks, nativeDeadline: self.deadline)
    }

    public func makeMessageAuthenticationChallenge(solanaCluster: Solana.Cluster?) -> WalletAuthenticationChallenge? {
        guard isActive, case .approveMessage(let action) = action,
              DappApprovalValidator.resolveMessagePayload(action.payload, cluster: solanaCluster, endpoints: action.solanaEndpoints) != nil else { return nil }
        return makeChallenge(.message(review: authenticationScope, cluster: solanaCluster))
    }

    public func makeTransactionAuthenticationChallenge(
        transaction: Transaction,
        reviewedNetwork: ResolvedEthereumNetwork
    ) -> WalletAuthenticationChallenge? {
        guard isActive, case .approveTransaction(let action) = action,
              TransactionReviewBinding.preservesPayload(transaction, reviewed: action.transaction),
              let execution = DappApprovalDecision.TransactionExecution(
                transaction, reviewedNetwork: reviewedNetwork,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
              ), execution.isApplicable(to: action) else { return nil }
        return makeChallenge(.transaction(review: authenticationScope, binding: .init(execution)))
    }

    private func makeChallenge(_ purpose: WalletAuthenticationChallenge.Purpose) -> WalletAuthenticationChallenge {
        authenticationChallenge?.invalidate()
        let challenge = WalletAuthenticationChallenge(authorityID: authorityID, purpose: purpose, approvalDeadline: deadline)
        authenticationChallenge = challenge
        return challenge
    }

    private func consumeMessageAuthorization(_ grant: WalletAuthenticationGrant, cluster: Solana.Cluster?) -> Bool {
        isActive && grant.consume(authorityID: authorityID, purpose: .message(review: authenticationScope, cluster: cluster))
    }

    private func consumeTransactionAuthorization(_ grant: WalletAuthenticationGrant, execution: DappApprovalDecision.TransactionExecution) -> Bool {
        isActive && grant.consume(authorityID: authorityID, purpose: .transaction(review: authenticationScope, binding: .init(execution)))
    }

    public func approveAccounts(_ accounts: [SpecificWalletAccount], ethereumNetwork: EthereumNetwork?) -> NativeApprovalOperation? {
        let identities = accounts.map { WalletAccountDescriptor(walletID: $0.walletId, account: $0.account) }
        return accept { approval, approvedAt, receipt in
            approval.acceptAccounts(selection: .init(accounts: identities, ethereumNetwork: ethereumNetwork),
                                    approvedAt: approvedAt, nativeReceipt: receipt)
        }
    }

    public func approveMessage(solanaCluster: Solana.Cluster?, authorization: WalletAuthenticationGrant) -> NativeApprovalOperation? {
        guard canAccept, consumeMessageAuthorization(authorization, cluster: solanaCluster) else { return nil }
        return accept { approval, approvedAt, receipt in
            approval.acceptMessage(cluster: solanaCluster, approvedAt: approvedAt, nativeReceipt: receipt)
        }
    }

    public func approveTransaction(_ transaction: Transaction, reviewedNetwork: ResolvedEthereumNetwork,
                                   authorization: WalletAuthenticationGrant) -> NativeApprovalOperation? {
        guard canAccept, case .approveTransaction(let action) = action,
              TransactionReviewBinding.preservesPayload(transaction, reviewed: action.transaction),
              let execution = DappApprovalDecision.TransactionExecution(transaction, reviewedNetwork: reviewedNetwork,
                  approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)),
              execution.isApplicable(to: action), consumeTransactionAuthorization(authorization, execution: execution) else {
            authorization.invalidate()
            return nil
        }
        return accept { approval, approvedAt, receipt in
            approval.acceptTransaction(execution: execution, approvedAt: approvedAt, nativeReceipt: receipt)
        }
    }

    public func approveAddEthereumChain() -> NativeApprovalOperation? {
        accept { approval, approvedAt, receipt in
            approval.acceptAddEthereumChain(approvedAt: approvedAt, nativeReceipt: receipt)
        }
    }

    public var canRetryAuthentication: Bool {
        isActive && deadline.remaining > 0
    }

    private var canAccept: Bool {
        guard canRetryAuthentication,
              access?.validateCredentials(for: authorityID) == true else { return false }
        return canRetryAuthentication
    }

    private func accept(_ decision: (ApprovalReview, Date, NativeDeliveryReceipt) -> ReviewConsent?) -> NativeApprovalOperation? {
        guard canAccept, let receipt,
              let consent = decision(approval, clock(), receipt) else { return nil }
        return NativeApprovalOperation(consent: consent, finalize: finalize)
    }

    public func register(_ participant: any NativeApprovalReviewTeardown) {
        guard isActive else {
            participant.invalidateNativeApprovalReview()
            return
        }
        participants = participants.filter { $0.value.value != nil }
        participants[ObjectIdentifier(participant)] = Participant(value: participant)
    }

    public func invalidate() {
        guard isActive else { return }
        isActive = false
        authenticationChallenge?.invalidate()
        authenticationChallenge = nil
        approval.invalidate()
        let activeParticipants = participants.values.compactMap(\.value)
        participants.removeAll()
        for participant in activeParticipants {
            participant.invalidateNativeApprovalReview()
        }
    }
}

public protocol NativeDeliveryStore: AnyObject, Sendable {
    func load(
        handle: RequestHandle
    ) async -> ExtensionBridge.SnapshotResult
    func recordNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        owner: NativeDeliveryOwner
    ) async -> ExtensionBridge.StoreMutationResult
    func reject(handle: RequestHandle) async ->
        ExtensionBridge.StoreMutationResult
    func interruptNativeApproval(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) async -> ExtensionBridge.NativeInterruptionResult
    func rejectNativeDelivery(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) async -> ExtensionBridge.StoreMutationResult
}

protocol NativeImmediateCompleting: Sendable {
    func completeNativeImmediate(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) async -> ExtensionBridge.StoreMutationResult
}

extension ExtensionBridge: NativeDeliveryStore, NativeImmediateCompleting {}


@MainActor
public final class NativeApprovalOperation {
    public enum Result: Equatable, Sendable { case responseReady, interruptionRequired, reviewRequired, nonceConflict, preflightExpired, pending }
    private let consent: ReviewConsent
    private let finalize: @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result

    fileprivate init(consent: ReviewConsent, finalize: @escaping @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result) {
        self.consent = consent
        self.finalize = finalize
    }

    public func attempt() async -> Result {
        await finalize(consent)
    }
}

@MainActor
public final class NativeApprovalResponse {
    private let binding: ExtensionBridge.RequestBinding
    private let persist: @MainActor @Sendable () async -> ExtensionBridge.StoreMutationResult

    fileprivate init(binding: ExtensionBridge.RequestBinding, persist: @escaping @MainActor @Sendable () async -> ExtensionBridge.StoreMutationResult) {
        self.binding = binding
        self.persist = persist
    }

    package var requiresFreshPreparationOnRetry: Bool { binding.replacementNonce != nil }
    package func matches(_ snapshot: ExtensionBridge.Snapshot) -> Bool { snapshot.requestBinding == binding }
    public func persistResponse() async -> ExtensionBridge.StoreMutationResult { await persist() }
}

@MainActor
public final class NativeApprovalAuthority {
    public enum Preparation: Sendable {
        case review(NativeApprovalReview)
        case immediate(NativeApprovalResponse)
        case unavailable, changed, retry
    }

    public struct Timing: Sendable {
        public let now: @Sendable () -> Date
        let monotonicClock: @Sendable () -> ContinuousClock.Instant
        public let uptime: @MainActor @Sendable () -> TimeInterval
        public let wait: @MainActor @Sendable (UInt64) async -> Void
        package let waitForPendingObservation: @MainActor @Sendable (UInt64) async -> Void
        public let waitForAuthenticationExpiry: @MainActor @Sendable (TimeInterval) async throws -> Void

        init(
            now: @escaping @Sendable () -> Date,
            monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            uptime: (@MainActor @Sendable () -> TimeInterval)? = nil,
            wait: @escaping @MainActor @Sendable (UInt64) async -> Void,
            waitForPendingObservation: (@MainActor @Sendable (UInt64) async -> Void)? = nil,
            waitForAuthenticationExpiry: (@MainActor @Sendable (TimeInterval) async throws -> Void)? = nil
        ) {
            self.now = now
            self.monotonicClock = monotonicClock
            self.uptime = uptime ?? { ProcessInfo.processInfo.systemUptime }
            self.wait = wait
            self.waitForPendingObservation = waitForPendingObservation ?? wait
            self.waitForAuthenticationExpiry = waitForAuthenticationExpiry ?? { seconds in
                let clock = ContinuousClock()
                try await clock.sleep(until: clock.now.advanced(by: .seconds(seconds)), tolerance: nil)
            }
        }

        static func live(now: @escaping @Sendable () -> Date,
                         monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant) -> Timing {
            Timing(now: now, monotonicClock: monotonicClock, wait: { nanoseconds in
                let clock = ContinuousClock()
                try? await clock.sleep(until: clock.now.advanced(by: .nanoseconds(Int64(clamping: nanoseconds))), tolerance: nil)
            })
        }
    }

    struct Environment: Sendable {
        let timing: Timing
        let messages: AuthorityMessages
        let authorityID: UUID
        let hooks: AuthorityExecutionHooks
        let prepare: @MainActor @Sendable (ExtensionBridge.RequestBinding, WalletReviewCatalog?) async -> DappRequestPreparation
        let reloadWallets: @MainActor @Sendable () async -> Bool
        let currentReviewCatalog: @MainActor @Sendable () -> WalletReviewCatalog?
        let attemptNativeDecision: @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result

        static func live(
            processor: DappRequestProcessor,
            wallets: WalletsManager,
            finalizer: NativeApprovalFinalizer,
            messages: AuthorityMessages,
            authorityID: UUID,
            timing: Timing,
            hooks: AuthorityExecutionHooks
        ) -> Environment {
            Environment(
                timing: timing,
                messages: messages,
                authorityID: authorityID,
                hooks: hooks,
                prepare: { await processor.prepare($0, catalog: $1) },
                reloadWallets: { await wallets.reloadFromStore() },
                currentReviewCatalog: { wallets.reviewCatalog() },
                attemptNativeDecision: { await finalizer.attempt(consent: $0) }
            )
        }
    }


    public let handle: RequestHandle
    public let nativeDeliveryNonce: NativeDeliveryNonce
    public var deliveryStore: any NativeDeliveryStore { store }
    private let store: any NativeDeliveryStore & NativeImmediateCompleting
    private let environment: Environment
    private var authenticatedAccess: WalletAccessSession?
    private var preparationRevision: UInt64 = 0
    private var currentReview: NativeApprovalReview?
    private let deadline: NativeApprovalDeadline

    public var messages: AuthorityMessages { environment.messages }
    public var timing: Timing { environment.timing }

    init(handle: RequestHandle, nativeDeliveryNonce: NativeDeliveryNonce, store: any NativeDeliveryStore & NativeImmediateCompleting, environment: Environment) {
        self.handle = handle
        self.nativeDeliveryNonce = nativeDeliveryNonce
        self.store = store
        self.environment = environment
        deadline = NativeApprovalDeadline(now: environment.timing.now, instant: environment.timing.monotonicClock)
    }

    package func observeAdmission(_ snapshot: ExtensionBridge.Snapshot) {
        guard snapshot.handle == handle, snapshot.nativeDeliveryNonce == nativeDeliveryNonce,
              let request = snapshot.request else { return }
        deadline.observe(wall: min(request.admissionDeadline, snapshot.pendingWallDeadline ?? request.admissionDeadline),
                         elapsed: snapshot.pendingDeadline)
    }

    package var remainingAdmissionLifetime: TimeInterval { deadline.remaining }
    package var needsExpiryPersistence: Bool { deadline.needsExpiryPersistence }

    public func acceptAccess(_ access: WalletAccessSession) -> Bool {
        guard access.validateCredentials(for: environment.authorityID) else { return false }
        if authenticatedAccess !== access {
            authenticatedAccess = access
            _ = retireCurrentPreparation()
        }
        return authenticatedAccess === access && permitsPresentation(access)
    }

    public func permitsPresentation(_ access: WalletAccessSession) -> Bool {
        authenticatedAccess === access && access.permitsAuthenticatedPresentation(for: environment.authorityID)
    }

    public func prepareReview(owner: NativeDeliveryOwner, access: WalletAccessSession,
                              until uptimeDeadline: TimeInterval? = nil) async -> Preparation {
        guard !Task.isCancelled, permitsPresentation(access) else { return .unavailable }
        let deadline = min(uptimeDeadline ?? .greatestFiniteMagnitude,
                           environment.timing.uptime() + NativeApprovalTiming.recoveryTimeout)
        guard deadline.isFinite, environment.timing.uptime() < deadline else { return .unavailable }
        let revision = retireCurrentPreparation()
        return await prepareScoped(owner: owner, access: access, revision: revision, deadline: deadline)
    }

    private func retireCurrentPreparation() -> UInt64 {
        preparationRevision &+= 1
        let revision = preparationRevision
        let previous = currentReview
        currentReview = nil
        previous?.invalidate()
        return revision
    }

    private func isCurrent(_ revision: UInt64, access: WalletAccessSession, deadline: TimeInterval) -> Bool {
        !Task.isCancelled && preparationRevision == revision && environment.timing.uptime() < deadline &&
            remainingAdmissionLifetime > 0 && permitsPresentation(access)
    }

    isolated deinit { currentReview?.invalidate() }

    private func prepareScoped(owner: NativeDeliveryOwner, access: WalletAccessSession, revision: UInt64, deadline: TimeInterval) async -> Preparation {
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        let loaded = await deliveryStore.load(handle: handle)
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        guard case .found(let initial) = loaded else {
            if case .unavailable = loaded { return .retry }
            return .changed
        }
        guard let binding = currentBinding(initial, owner: owner) else {
            return initial.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier == owner.runtimeInstanceIdentifier
                ? .unavailable : .changed
        }
        guard remainingAdmissionLifetime > 0 else { return .unavailable }
        var preparation = await environment.prepare(binding, nil)
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        if case .needsCatalog = preparation {
            guard await environment.reloadWallets() else { return .retry }
        }
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        let refreshed = await deliveryStore.load(handle: handle)
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        guard case .found(let current) = refreshed else {
            if case .unavailable = refreshed { return .retry }
            return .changed
        }
        guard let refreshedBinding = currentBinding(current, owner: owner) else {
            return current.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier == owner.runtimeInstanceIdentifier
                ? .unavailable : .changed
        }
        guard refreshedBinding == binding else { return .changed }
        guard remainingAdmissionLifetime > 0 else { return .unavailable }
        if case .needsCatalog(let resolve) = preparation {
            guard let reviewedCatalog = environment.currentReviewCatalog() else { return .retry }
            preparation = await resolve(reviewedCatalog)
            guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
            let reloaded = await deliveryStore.load(handle: handle)
            guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
            guard case .found(let afterPreparation) = reloaded else {
                if case .unavailable = reloaded { return .retry }
                return .changed
            }
            guard let finalBinding = currentBinding(afterPreparation, owner: owner) else {
                return afterPreparation.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier == owner.runtimeInstanceIdentifier
                    ? .unavailable : .changed
            }
            guard finalBinding == binding else { return .changed }
            guard let currentCatalog = environment.currentReviewCatalog(),
                  currentCatalog.identity == reviewedCatalog.identity,
                  currentCatalog.orderedAccounts == reviewedCatalog.orderedAccounts,
                  currentCatalog.knownAccounts == reviewedCatalog.knownAccounts else { return .retry }
        }
        guard isCurrent(revision, access: access, deadline: deadline) else { return .unavailable }
        let receipt = NativeDeliveryReceipt(nativeDeliveryNonce: nativeDeliveryNonce, owner: owner)
        switch preparation {
        case .needsCatalog: return .unavailable
        case .unavailable: return .retry
        case .approval(let intent):
            guard intent.binding == binding else { return .unavailable }
            let review = NativeApprovalReview(intent: intent, authorityID: environment.authorityID,
                clock: environment.timing.now, monotonicClock: environment.timing.monotonicClock,
                hooks: environment.hooks, access: access, receipt: receipt, deadline: self.deadline,
                finalize: { [environment] consent in
                    await AuthorityExecutionHooks.$current.withValue(environment.hooks) {
                        await environment.attemptNativeDecision(consent)
                    }
                })
            guard isCurrent(revision, access: access, deadline: deadline) else { review.invalidate(); return .unavailable }
            currentReview = review
            return .review(review)
        case .immediate(let resolution):
            let store = store
            let handle = handle
            let nonce = nativeDeliveryNonce
            return .immediate(NativeApprovalResponse(binding: binding) { [environment] in
                await AuthorityExecutionHooks.$current.withValue(environment.hooks) {
                    await store.completeNativeImmediate(handle: handle, nativeDeliveryNonce: nonce,
                        runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier, expectedBinding: binding, resolution: resolution)
                }
            })
        }
    }

    private func currentBinding(_ snapshot: ExtensionBridge.Snapshot, owner: NativeDeliveryOwner) -> ExtensionBridge.RequestBinding? {
        guard snapshot.handle == handle, snapshot.nativeDeliveryNonce == nativeDeliveryNonce,
              case .queued(_, .delivered(let receipt)) = snapshot.state,
              receipt.nativeDeliveryNonce == nativeDeliveryNonce, receipt.owner == owner else { return nil }
        observeAdmission(snapshot)
        return snapshot.requestBinding
    }
}

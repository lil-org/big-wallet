import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import CryptoKit
import Foundation
import Synchronization

enum WalletAuthorityRemoval: Sendable {
    case wallet(id: String)
    case accounts(Set<WalletAccountDescriptor>)

    func matches(_ account: WalletAccountDescriptor) -> Bool {
        switch self {
        case .wallet(let id): return account.walletID == id
        case .accounts(let accounts): return accounts.contains(account)
        }
    }
}

struct PreparedWalletSourceMutation<Payload> {
    let payload: Payload
    let authorityRemovals: [WalletAuthorityRemoval]
}

protocol WalletSourceMutating: Sendable {
    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result
}

public actor ExtensionBridge {

    public struct Snapshot: Sendable {
        public enum State: Sendable {
            case queued(request: SafariRequest, approval: QueuedApproval)
            case approving(request: SafariRequest, nativeApproval: NativeApproval?)
            case responded
        }

        public enum QueuedApproval: Sendable {
            case unowned
            case delivered(NativeDeliveryReceipt)
        }

        public struct NativeApproval: Sendable {
            public let receipt: NativeDeliveryReceipt
            public let approvedAt: Date
            public let executionContext: NativeExecutionContext?
        }

        public let handle: RequestHandle
        public let state: State
        public let nativeDeliveryNonce: NativeDeliveryNonce
        public let host: String
        public let configurationKey: String
        public let revisions: ProviderRevisions
        public let createdAt: Date
        public let enqueueAttempt: String
        public let sequence: Int
        public let isManualSwitch: Bool
        let requestBinding: RequestBinding?
        let activeClaimID: UUID?
        let pendingDeadline: ContinuousClock.Instant?
        let pendingWallDeadline: Date?

        init(
            handle: RequestHandle,
            state: State,
            nativeDeliveryNonce: NativeDeliveryNonce,
            host: String,
            configurationKey: String,
            revisions: ProviderRevisions,
            createdAt: Date,
            enqueueAttempt: String,
            sequence: Int,
            requestBinding: RequestBinding? = nil,
            activeClaimID: UUID? = nil,
            pendingDeadline: ContinuousClock.Instant? = nil,
            pendingWallDeadline: Date? = nil,
            isManualSwitch: Bool = false
        ) {
            self.handle = handle
            self.state = state
            self.nativeDeliveryNonce = nativeDeliveryNonce
            self.host = host
            self.configurationKey = configurationKey
            self.revisions = revisions
            self.createdAt = createdAt
            self.enqueueAttempt = enqueueAttempt
            self.sequence = sequence
            self.requestBinding = requestBinding
            self.activeClaimID = activeClaimID
            self.pendingDeadline = pendingDeadline
            self.pendingWallDeadline = pendingWallDeadline
            switch state {
            case .queued(let request, _), .approving(let request, _):
                self.isManualSwitch = request.provider == .unknown && request.name == "switchAccount"
            case .responded:
                self.isManualSwitch = isManualSwitch
            }
        }

        public var phase: RequestPhase {
            switch state {
            case .queued: return .queued
            case .approving: return .approving
            case .responded: return .responded
            }
        }

        public var request: SafariRequest? {
            switch state {
            case .queued(let request, _), .approving(let request, _): return request
            case .responded: return nil
            }
        }

        public var nativeApproval: NativeApproval? {
            switch state {
            case .approving(_, let approval): return approval
            case .queued, .responded: return nil
            }
        }

        public var nativeDeliveryReceipt: NativeDeliveryReceipt? {
            if case .queued(_, .delivered(let receipt)) = state { return receipt }
            return nativeApproval?.receipt
        }

        public var nativeExecutionContext: NativeExecutionContext? {
            nativeApproval?.executionContext
        }

        public var isQueuedForNativeApproval: Bool {
            switch state {
            case .queued(_, .delivered): return true
            case .queued, .approving, .responded: return false
            }
        }

        public var hasActiveExecution: Bool {
            switch state {
            case .approving: return true
            case .queued, .responded: return false
            }
        }
    }

    public enum AuthorityReadResult: Sendable { case snapshot(RequestAuthoritySnapshot), unavailable }
    public enum AuthorityMutationResult: Sendable { case revoked(RequestAuthoritySnapshot), stale(RequestAuthoritySnapshot), unavailable }

    public enum RecoveryRequestsResult: Sendable {
        case available([RecoveryRequest], hasNotifications: Bool = false)
        case partial([RecoveryRequest], hasNotifications: Bool = false)
        case unavailable
    }

    struct ClaimDeadline: Sendable {
        private(set) var wall: Date
        private var continuous: ContinuousClock.Instant
        private let clock: @Sendable () -> ContinuousClock.Instant

        init(now: Date, cutoff: Date, start: ContinuousClock.Instant, clock: @escaping @Sendable () -> ContinuousClock.Instant) {
            self.clock = clock
            wall = min(now.addingTimeInterval(ExtensionBridge.executionLifetime), cutoff)
            continuous = start + .seconds(wall.timeIntervalSince(now))
        }

        var hasElapsed: Bool { clock() >= continuous }

        mutating func shorten(to snapshot: Snapshot) {
            if let cutoff = snapshot.pendingWallDeadline { wall = min(wall, cutoff) }
            if let cutoff = snapshot.pendingDeadline { continuous = min(continuous, cutoff) }
        }

        func remaining(at now: Date) -> Duration {
            min(continuous - clock(), .seconds(min(ExtensionBridge.executionLifetime, wall.timeIntervalSince(now))))
        }
    }

    enum ExecutionAuthority: Equatable, Sendable {
        case ordinary(deadline: Date)
        case native(approvedAt: Date, context: NativeExecutionContext)

        var executionDeadline: Date {
            switch self {
            case .ordinary(let deadline): return deadline
            case .native(_, let context): return context.executionDeadline
            }
        }

        func isWithinExecutionWindow(at now: Date) -> Bool {
            guard now < executionDeadline else { return false }
            if case .native(_, let context) = self { return now >= context.observedAt }
            return true
        }

        func allowsExecution(at now: Date, isCancelled: Bool) -> Bool {
            !isCancelled && isWithinExecutionWindow(at: now)
        }

        func isWithinClaimLifetime(at now: Date) -> Bool {
            let remaining = executionDeadline.timeIntervalSince(now)
            return remaining > 0 && remaining <= ExtensionBridge.executionLifetime
        }

        func allowsStoredExecution(at now: Date, isCancelled: Bool) -> Bool {
            guard allowsExecution(at: now, isCancelled: isCancelled) else { return false }
            if case .ordinary = self { return isWithinClaimLifetime(at: now) }
            return true
        }

        func signingDeadline(for request: SafariRequest) -> Date {
            min(executionDeadline, nativeTransactionDecisionDeadline(for: request) ?? executionDeadline)
        }

        func isDecisionFresh(for request: SafariRequest, at now: Date) -> Bool {
            guard case .native(let approvedAt, _) = self,
                  let deadline = nativeTransactionDecisionDeadline(for: request) else { return true }
            return now >= approvedAt && now < deadline
        }

        private func nativeTransactionDecisionDeadline(for request: SafariRequest) -> Date? {
            guard case .native(let approvedAt, _) = self else { return nil }
            let transaction: Bool
            switch request.body {
            case .ethereum(let body):
                transaction = body.method == .signTransaction
            case .solana(let body):
                transaction = body.method == .signTransaction || body.method == .signAllTransactions ||
                    body.method == .signAndSendTransaction
            case .unknown:
                transaction = false
            }
            return transaction ? approvedAt.addingTimeInterval(ExtensionBridge.maximumTransactionDecisionAge) : nil
        }
    }

    package struct ReceiptTime: Sendable {
        let date: Date
        let instant: ContinuousClock.Instant
        let clock: @Sendable () -> Date
        let monotonicClock: @Sendable () -> ContinuousClock.Instant

        package init(clock: @escaping @Sendable () -> Date = Date.init,
                     monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
            self.clock = clock
            self.monotonicClock = monotonicClock
            instant = monotonicClock()
            date = clock()
        }
    }

    public struct Ingress: Sendable {
        struct ApprovalWindow: Sendable {
            let deadline: Date
            let elapsedDeadline: ContinuousClock.Instant
            let monotonicClock: @Sendable () -> ContinuousClock.Instant

            init?(raw: Any?, request: SafariRequest, receivedAt: ReceiptTime) {
                guard let fields = raw as? [String: Any],
                      let cutoff = fields["deadline"] as? Int, cutoff <= request.admissionDeadlineMilliseconds,
                      let remaining = fields["remaining"] as? Int else { return nil }
                deadline = Date(timeIntervalSince1970: TimeInterval(cutoff) / 1_000)
                let budget = min(TimeInterval(remaining) / 1_000, max(0, deadline.timeIntervalSince(receivedAt.date)))
                elapsedDeadline = receivedAt.instant + .seconds(budget)
                monotonicClock = receivedAt.monotonicClock
            }

            func cutoff(at now: Date) -> Date {
                let remaining = (elapsedDeadline - monotonicClock()) / Duration.seconds(1)
                return min(deadline, now.addingTimeInterval(remaining))
            }
        }

        public let request: SafariRequest
        let canonicalPayload: WireProtocol.JSONObject
        let fingerprint: Data
        let authority: RequestAuthorityVersion
        package let replayOnly: Bool
        let responseOwner: NativeRequestContext.ResponseOwner
        let approvalWindow: ApprovalWindow?
        var transportContext: NativeRequestContext? = nil

        func approvalCutoff(at now: Date) -> Date {
            approvalWindow?.cutoff(at: now) ?? request.admissionDeadline
        }
    }

    final class OperationLease: Sendable {
        let fileURL: URL
        private let lock: CrossProcessFileLock
        var heldFileMetadata: FileDescriptorMetadata? { lock.heldFileMetadata }

        init(fileURL: URL, lock: CrossProcessFileLock) {
            self.fileURL = fileURL
            self.lock = lock
        }

        func release() {
            lock.release()
        }
        deinit { release() }
    }

    public enum AdmissionKind: Equatable, Sendable {
        case new, replay, coalesced
    }

    public enum EnqueueResult: Sendable {
        case accepted(
            handle: RequestHandle,
            approvalRequired: Bool,
            authority: RequestAuthoritySnapshot,
            admissionKind: AdmissionKind,
            nativeDeliveryNonce: NativeDeliveryNonce
        )
        case unauthorized(RequestAuthoritySnapshot, staleNonceEpoch: Bool = false)
        case invalidTransaction(TransactionParsingError)
        case expired, rejected, submissionUnknown, submissionRejected, manualSwitchCapacityReached, originCapacityReached, unavailable
    }

    public enum AdmissionDeadlineDisposition: Equatable, Sendable {
        case admissible, expired, invalid
    }

    public enum DappIngressResult: Sendable { case accepted(Ingress), payloadTooLarge, invalid }
    public enum SnapshotResult: Sendable { case found(Snapshot), missing, unavailable }

    public struct DeliveryObservation: Equatable, Sendable {
        public let handle: RequestHandle
        public let configurationKey: String
        public let phase: RequestPhase
        public let isManualSwitch: Bool
        public let nativeDeliveryNonce: NativeDeliveryNonce
        public let nativeDeliveryReceipt: NativeDeliveryReceipt?
    }

    public enum DeliveryObservationResult: Sendable { case found(DeliveryObservation), missing, unavailable }

    public struct QueueEntry: Sendable {
        public let handle: RequestHandle
        public let configurationKey: String
        public let createdAt: Date
        public let sequence: Int
        public let phase: RequestPhase
    }

    public enum QueueResult: Sendable {
        case available([RequestHandle: QueueEntry])
        case partial([RequestHandle: QueueEntry], deferred: Set<RequestHandle>)
        case unavailable
    }

    enum ApprovalClaimResult: Equatable, Sendable {
        case claimed(ApprovalClaim), executing, responded, missing, unavailable
    }

    enum NativeExecutionClaimResult: Equatable, Sendable {
        case claimed(ApprovalClaim)
        case ownershipLost, executing, responded, missing, unavailable, reviewRequired
    }

    public enum StoreMutationResult: Equatable, Sendable {
        case persisted, ownershipLost, retryablePersistenceFailure
    }

    public enum NativeInterruptionResult: Equatable, Sendable {
        case interrupted, responseReady, ownershipLost, retryablePersistenceFailure
    }

    enum AuthorizeExecutionResult: Equatable, Sendable {
        case authorized(ApprovedExecutionPermit), nonceConflict, preflightExpired, ownershipLost, retryablePersistenceFailure
    }

    enum BroadcastPreparationResult: Equatable, Sendable {
        case prepared(BroadcastDispatchPermit), notSubmitted, ownershipLost, retryablePersistenceFailure
    }

    public struct ResponseDelivery: Sendable {
        public let response: WireProtocol.JSONObject
        public let state: RequestAuthoritySnapshot
        package let addsEthereumChain: Bool
    }

    public enum ResponseReadResult: Sendable { case response(ResponseDelivery), journalReceipt(WireProtocol.JSONObject), pending, expired, missing, unavailable }
    public enum ResponseStatusResult: Equatable, Sendable { case pending, ethereumTransfer, ready, readyWithNetworkChange, missing, unavailable }
    public enum CompletionResult: Equatable, Sendable { case applied, appliedWithNetworkChange, missing, pending, unavailable }
    public enum ResponseAccessResult: Equatable, Sendable { case authorized, missing, unavailable }

    public static let workflowVersion = WireProtocol.workflowVersion
    public static let maximumPayloadBytes = WireProtocol.maximumPayloadBytes
    public static let maximumRequestsPerHost = WireProtocol.maximumRequestsPerHost
    public static let maximumRequests = WireProtocol.maximumRequests
    public static let maximumRetainedRequests = WireProtocol.maximumRetainedRequests
    public static let maximumRetainedRequestsPerOrigin = 12
    public static let maximumGlobalRetainedRequests = maximumRetainedRequests
    public static let maximumStoredRecordBytes = maximumPayloadBytes * 2
    public static let maximumRetainedBytes = maximumRetainedRequests * maximumStoredRecordBytes
    public static let maximumRetainedBytesPerOrigin =
        maximumRetainedRequestsPerOrigin * maximumStoredRecordBytes
    public static let executionLifetime: TimeInterval = 150
    public static let maximumTransactionDecisionAge = TransactionApprovalOperations.maximumDecisionAge
    public static let requestTTL: TimeInterval = TimeInterval(WireProtocol.requestTTLMilliseconds) / 1_000
    public static let admissionDeadlineFutureSkew: TimeInterval = 60
    public static let responseExpiry: TimeInterval = TimeInterval(WireProtocol.responseExpiryMilliseconds) / 1_000

    private let store: ExtensionRequestFileStore
    private let hooks: AuthorityExecutionHooks
    private var admissionLookupsInFlight = 0
    private var completionLookupsInFlight = 0
    init(store: ExtensionRequestFileStore, hooks: AuthorityExecutionHooks = .none) {
        self.store = store
        self.hooks = hooks
    }

    public static func payloadData(
        _ payload: [String: Any],
        options: JSONSerialization.WritingOptions = []
    ) -> Data? {
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload, options: options)
    }

    public static func isPayloadWithinLimit(_ payload: [String: Any]) -> Bool {
        payloadData(payload).map { $0.count <= maximumPayloadBytes } ?? false
    }

    static func dappIngressResult(
        request: SafariRequest,
        rawObject: [String: Any],
        responseOwner: NativeRequestContext.ResponseOwner,
        receivedAt: ReceiptTime = .init()
    ) -> DappIngressResult {
        guard let wire = WireProtocol.object(.dappRequest, value: rawObject) else { return .invalid }
        return dappIngressResult(request: request, wire: wire, responseOwner: responseOwner, receivedAt: receivedAt)
    }

    static func dappIngressResult(
        request: SafariRequest,
        wire: WireProtocol.ValidatedObject,
        responseOwner: NativeRequestContext.ResponseOwner,
        receivedAt: ReceiptTime = .init()
    ) -> DappIngressResult {
        guard wire.contract == .dappRequest, responseOwner.isValid else { return .invalid }
        var rawObject = wire.json
        guard let body = rawObject["body"] as? [String: Any] else { return .invalid }
        rawObject["body"] = request.body.admissionBody(body)
        let replayOnly = rawObject.removeValue(forKey: "replayOnly") as? Bool ?? false
        let window: Ingress.ApprovalWindow?
        if let raw = rawObject.removeValue(forKey: "approvalWindow") {
            guard let parsed = Ingress.ApprovalWindow(raw: raw, request: request, receivedAt: receivedAt) else { return .invalid }
            window = parsed
        } else {
            window = nil
        }
        guard request.workflowVersion == workflowVersion,
              isValidIdentity(
                  host: request.host,
                  configurationKey: request.configurationKey
              ),
              rawObject["configurationKey"] as? String == request.configurationKey,
              isValidEnqueueAttempt(request.enqueueAttempt),
              let authorityJSON = rawObject["authority"] as? [String: Any],
              let authority = RequestAuthorityVersion(validatedJSON: authorityJSON),
              let canonicalPayload = WireProtocol.JSONObject(rawObject) else {
            return .invalid
        }
        guard isPayloadWithinLimit(rawObject) else { return .payloadTooLarge }
        guard let fingerprint = correlationFingerprint(rawObject) else {
            return .invalid
        }
        return .accepted(Ingress(
            request: request,
            canonicalPayload: canonicalPayload,
            fingerprint: fingerprint,
            authority: authority,
            replayOnly: replayOnly,
            responseOwner: responseOwner,
            approvalWindow: window,
            transportContext: nil
        ))
    }

    static func correlationFingerprint(_ rawObject: [String: Any]) -> Data? {
        var correlationObject = rawObject
        correlationObject.removeValue(forKey: "authority")

        guard let data = payloadData(correlationObject, options: [.sortedKeys]) else {
            return nil
        }
        return Data(SHA256.hash(data: data))
    }

    public static func isValidIdentity(
        host: String,
        configurationKey: String
    ) -> Bool {
        NativeRequestContext.SiteIdentity.validatedURL(for: configurationKey) != nil &&
            NativeRequestContext.SiteIdentity.host(for: configurationKey).utf8.elementsEqual(host.utf8)
    }

    public static func isValidEnqueueAttempt(_ value: String) -> Bool {
        WireProtocol.validate(.privateToken, value: value)
    }

    public static func admissionDeadlineDisposition(
        _ deadline: Date,
        now: Date
    ) -> AdmissionDeadlineDisposition {
        guard deadline > now else { return .expired }
        guard deadline <= now.addingTimeInterval(
            requestTTL + admissionDeadlineFutureSkew
        ) else { return .invalid }
        return .admissible
    }

    public static func lowercaseUUID(_ rawValue: String) -> UUID? {
        guard WireProtocol.validate(.requestToken, value: rawValue),
              let value = UUID(uuidString: rawValue) else { return nil }
        return value
    }

    public static func admittedIngress(wire: WireProtocol.ValidatedObject,
                                       context: NativeRequestContext) -> DappIngressResult {
        admittedIngress(wire: wire, context: context, receivedAt: .init())
    }

    package static func admittedIngress(wire: WireProtocol.ValidatedObject,
                                        context: NativeRequestContext, receivedAt: ReceiptTime) -> DappIngressResult {
        guard wire.contract == .dappRequest, let request = SafariRequest(wire: wire),
              context.authorizes(request), let responseOwner = context.responseOwner else { return .invalid }
        if case .ethereum(let body) = request.body, body.method == .ecRecover { return .invalid }
        switch dappIngressResult(request: request, wire: wire, responseOwner: responseOwner, receivedAt: receivedAt) {
        case .accepted(var ingress):
            if case .site = context.source, request.provider != .unknown, ingress.approvalWindow == nil { return .invalid }
            ingress.transportContext = context
            return .accepted(ingress)
        case .payloadTooLarge: return .payloadTooLarge
        case .invalid: return .invalid
        }
    }

    public func enqueue(
        ingress: Ingress,
        profileIdentifier: UUID?,
        privateBrowsing: Bool = false
    ) async -> EnqueueResult {
        guard !privateBrowsing else { return .rejected }
        if let context = ingress.transportContext {
            guard !context.privateBrowsing, context.profileIdentifier == profileIdentifier,
                  context.responseOwner == ingress.responseOwner else { return .rejected }
        }
        guard !Task.isCancelled else { return .unavailable }
        let rejection: TransactionParsingError?
        if case .ethereum(let body) = ingress.request.body, body.rejectsTransactionInput {
            rejection = await body.transactionRejection()
            guard !Task.isCancelled else { return .unavailable }
        } else {
            rejection = nil
        }
        let result: EnqueueResult
        switch store.admission.beginAdmission(ingress: ingress, profileIdentifier: profileIdentifier, transactionRejection: rejection) {
        case .completed(let completed):
            result = completed
        case .needsNetwork(let admission):
            guard admissionLookupsInFlight < Self.maximumRequests else { return .unavailable }
            admissionLookupsInFlight += 1
            let resolved = await store.admission.resolveAdmission(admission)
            admissionLookupsInFlight -= 1
            guard let resolved, !Task.isCancelled else { return .unavailable }
            result = store.admission.completeAdmission(resolved)
        }
        if case .accepted(let handle, _, _, _, _) = result {
            hooks.event(.init(.requestAdmitted, handle: handle))
        }
        return result
    }

    public func configurationSnapshot(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool = true) -> AuthorityReadResult {
        store.configurationSnapshot(configurationKey: configurationKey, profileIdentifier: profileIdentifier, includeNonceEpoch: includeNonceEpoch)
    }

    public func revoke(configurationKey: String, provider: InpageProvider, attempt: String,
                expected: RequestAuthorityVersion, profileIdentifier: UUID?) -> AuthorityMutationResult {
        let result = store.revoke(configurationKey: configurationKey, provider: provider, attempt: attempt,
                                  expected: expected, profileIdentifier: profileIdentifier)
        return result
    }

    public func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool = false) -> RecoveryRequestsResult {
        store.listRecoveryRequests(profileIdentifier: profileIdentifier, maintaining: maintaining)
    }

    public func takeConfigurationNotifications(
        profileIdentifier: UUID?,
        includeRetries: Bool,
        cycleToken: String
    ) -> [ConfigurationNotification]? {
        store.takeConfigurationNotifications(
            profileIdentifier: profileIdentifier,
            includeRetries: includeRetries,
            cycleToken: cycleToken
        )
    }

    public func acknowledgeConfigurationNotifications(
        _ tokens: [UUID], profileIdentifier: UUID?
    ) -> StoreMutationResult {
        store.acknowledgeConfigurationNotifications(tokens, profileIdentifier: profileIdentifier)
    }

    public func confirmResponseStatus(
        handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess
    ) -> ResponseStatusResult {
        store.delivery.confirmResponseStatus(handle: handle, configurationKey: configurationKey, access: access)
    }

    public func applyCompletedResponses(
        _ items: [InternalSafariRequest.CompletionIdentity], profileIdentifier: UUID?
    ) -> [CompletionResult]? {
        store.delivery.applyCompletedResponses(items, profileIdentifier: profileIdentifier)
    }

    public func releaseResponse(
        handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess
    ) -> StoreMutationResult {
        store.delivery.releaseResponse(handle: handle, configurationKey: configurationKey, access: access)
    }

    public func authorityIsCurrent(handle: RequestHandle) -> Bool {
        store.authorityIsCurrent(handle: handle)
    }

    public func list(profileIdentifier: UUID?) -> QueueResult {
        store.list(profileIdentifier: profileIdentifier)
    }

    public func performMaintenance() {
        store.performMaintenance()
    }

    public func performMaintenance(profileIdentifier: UUID?) {
        store.performMaintenance(profileIdentifier: profileIdentifier)
    }

    public func responseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ResponseStatusResult {
        store.delivery.responseStatus(
            handle: handle, configurationKey: configurationKey, access: access
        )
    }

    public func authorizeResponseAccess(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ResponseAccessResult {
        store.delivery.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: access)
    }

    public func observeDelivery(handle: RequestHandle) -> DeliveryObservationResult { store.observeDelivery(handle: handle) }

    public func load(handle: RequestHandle) -> SnapshotResult { store.execution.load(handle: handle) }
    typealias TransactionNonceReview = (binding: RequestBinding, review: ReviewedTransaction, catalogDigest: Data?)

    func claim(handle: RequestHandle, transactionReview: TransactionNonceReview? = nil) -> ApprovalClaimResult {
        store.execution.claim(handle: handle, transactionReview: transactionReview)
    }
    func claimNativeExecution(consent: ReviewConsent) -> NativeExecutionClaimResult {
        store.execution.claimNativeExecution(consent: consent)
    }

    public func recordNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        owner: NativeDeliveryOwner
    ) -> StoreMutationResult {
        store.execution.recordNativeDeliveryReceipt(
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce,
            owner: owner
        )
    }

    public func clearNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> StoreMutationResult {
        store.execution.clearNativeDeliveryReceipt(
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtimeInstanceIdentifier
        )
    }

    public func interruptNativeApproval(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> NativeInterruptionResult {
        store.execution.interruptNativeApproval(
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtimeInstanceIdentifier
        )
    }

    func completeNativeImmediate(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID,
        expectedBinding: RequestBinding? = nil,
        resolution: ImmediateResolution
    ) async -> StoreMutationResult {
        await completeImmediate(store.execution.beginNativeImmediateCompletion(
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtimeInstanceIdentifier,
            expectedBinding: expectedBinding,
            resolution: resolution
        ))
    }

    public func rejectNativeDelivery(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> StoreMutationResult {
        store.execution.rejectNativeDelivery(
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtimeInstanceIdentifier
        )
    }

    func abandon(claim: ApprovalClaim, discardPopupNonce: Bool = false) -> StoreMutationResult {
        store.execution.abandon(claim: claim, discardPopupNonce: discardPopupNonce)
    }

    func returnToReview(claim: ApprovalClaim, consent: ReviewConsent, preservingReplacementNonce: Bool = false) -> StoreMutationResult {
        store.execution.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: preservingReplacementNonce)
    }

    func completeImmediate(handle: RequestHandle, expectedBinding: RequestBinding? = nil, resolution: ImmediateResolution) async -> StoreMutationResult {
        await completeImmediate(store.execution.beginImmediateCompletion(handle: handle, expectedBinding: expectedBinding, resolution: resolution))
    }

    private func completeImmediate(_ step: ExtensionRequestExecution.ImmediateCompletionStep) async -> StoreMutationResult {
        switch step {
        case .completed(let result): return result
        case .needsResolution(let completion):
            guard completion.requiresNetworkResolution else { return store.execution.completeImmediate(completion) }
            guard !Task.isCancelled else { return .ownershipLost }
            guard completionLookupsInFlight < Self.maximumRequests else { return .retryablePersistenceFailure }
            completionLookupsInFlight += 1
            defer { completionLookupsInFlight -= 1 }
            do {
                guard let resolved = try await store.execution.resolveImmediateCompletion(completion) else { return .ownershipLost }
                return store.execution.commitImmediateCompletion(resolved)
            } catch {
                return Task.isCancelled ? .ownershipLost : .retryablePersistenceFailure
            }
        }
    }

    public func reject(handle: RequestHandle) -> StoreMutationResult {
        store.execution.reject(handle: handle)
    }

    func authorize(
        claim: ApprovalClaim,
        approval: ResolvedDappApproval
    ) -> AuthorizeExecutionResult {
        store.execution.authorize(claim: claim, approval: approval)
    }

    func complete(claim: ApprovalClaim, resolution: ImmediateResolution) async -> StoreMutationResult {
        await completeImmediate(store.execution.beginImmediateCompletion(claim: claim, resolution: resolution))
    }

    func prepareBroadcast(
        permit: ApprovedExecutionPermit,
        broadcast: PreparedBroadcast
    ) -> BroadcastPreparationResult {
        store.execution.prepareBroadcast(permit: permit, broadcast: broadcast)
    }

    func complete(permit: ApprovedExecutionPermit, result: ApprovedCompletion) async -> StoreMutationResult {
        let retryDeadline = ContinuousClock.now.advanced(by: .seconds(Self.executionLifetime))
        var retryDelay = Duration.milliseconds(10)
        var retryingCompletion = false
        defer { if retryingCompletion { permit.releaseLease() } }
        while true {
            if retryingCompletion && (Task.isCancelled || !permit.canRetryCompletion || ContinuousClock.now >= retryDeadline) {
                return .ownershipLost
            }
            guard let prepared = await store.execution.prepareApprovedCompletion(permit: permit, result: result) else {
                return .ownershipLost
            }
            if retryingCompletion && (Task.isCancelled || !permit.canRetryCompletion || ContinuousClock.now >= retryDeadline) {
                prepared.releaseAvailability()
                return .ownershipLost
            }
            switch store.execution.attemptCompletion(prepared) {
            case .finished(let completed): return completed
            case .retry:
                retryingCompletion = true
                do { try await Task.sleep(for: retryDelay) }
                catch { return .ownershipLost }
                retryDelay = min(retryDelay * 2, .milliseconds(250))
            }
        }
    }

    func abandon(permit: ApprovedExecutionPermit, retryExpiredPreflight: Bool = false) -> StoreMutationResult {
        store.execution.abandon(permit: permit, retryExpiredPreflight: retryExpiredPreflight)
    }

    public func pollResponse(
        handle: RequestHandle, configurationKey: String, maintenance: ResponseMaintenance,
        document: NativeRequestContext.DocumentIdentity
    ) -> ResponseReadResult {
        store.delivery.pollResponse(handle: handle, configurationKey: configurationKey, maintenance: maintenance, document: document)
    }

    public func prepareResponseDelivery(
        handle: RequestHandle,
        configurationKey: String,
        document: NativeRequestContext.DocumentIdentity
    ) -> ResponseReadResult {
        store.delivery.prepareResponseDelivery(handle: handle, configurationKey: configurationKey, document: document)
    }

    public func recoverMissingEthereumResponse(handle: RequestHandle, configurationKey: String,
                                              access: NativeRequestContext.ResponseAccess) -> ResponseReadResult {
        store.delivery.recoverMissingEthereumResponse(handle: handle, configurationKey: configurationKey, access: access)
    }

    public func acknowledgeResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> StoreMutationResult {
        store.delivery.acknowledgeResponse(
            handle: handle,
            configurationKey: configurationKey,
            access: access
        )
    }

}

protocol PopupRequestStore: AnyObject, Sendable {
    func authorityIsCurrent(handle: RequestHandle) async -> Bool
    func list(profileIdentifier: UUID?) async -> ExtensionBridge.QueueResult
    func load(handle: RequestHandle) async -> ExtensionBridge.SnapshotResult
    func claim(handle: RequestHandle, transactionReview: ExtensionBridge.TransactionNonceReview?) async -> ExtensionBridge.ApprovalClaimResult
    func completeImmediate(handle: RequestHandle, expectedBinding: ExtensionBridge.RequestBinding?, resolution: ImmediateResolution) async -> ExtensionBridge.StoreMutationResult
    func reject(handle: RequestHandle) async -> ExtensionBridge.StoreMutationResult
    func abandon(claim: ExtensionBridge.ApprovalClaim, discardPopupNonce: Bool) async -> ExtensionBridge.StoreMutationResult
    func returnToReview(
        claim: ExtensionBridge.ApprovalClaim,
        consent: ReviewConsent,
        preservingReplacementNonce: Bool
    ) async -> ExtensionBridge.StoreMutationResult
    func authorize(
        claim: ExtensionBridge.ApprovalClaim,
        approval: ResolvedDappApproval
    ) async -> ExtensionBridge.AuthorizeExecutionResult
    func complete(
        claim: ExtensionBridge.ApprovalClaim,
        resolution: ImmediateResolution
    ) async -> ExtensionBridge.StoreMutationResult
    func prepareBroadcast(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        broadcast: PreparedBroadcast
    ) async -> ExtensionBridge.BroadcastPreparationResult
    func complete(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) async -> ExtensionBridge.StoreMutationResult
    func abandon(permit: ExtensionBridge.ApprovedExecutionPermit, retryExpiredPreflight: Bool) async -> ExtensionBridge.StoreMutationResult
}

extension ExtensionBridge: PopupRequestStore {}

protocol NativeApprovalStore: PopupRequestStore {
    func claimNativeExecution(consent: ReviewConsent) async -> ExtensionBridge.NativeExecutionClaimResult
}

extension ExtensionBridge: NativeApprovalStore {}

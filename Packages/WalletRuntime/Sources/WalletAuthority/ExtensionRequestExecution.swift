import CryptoKit
import Foundation
import Synchronization
import WalletDomain
import WalletStorageSupport

struct ExtensionRequestExecution: Sendable {
    private typealias Record = ExtensionRequestProfile.Record
    private typealias ReceiptIdentity = ExtensionRequestProfile.ReceiptIdentity

    let store: ExtensionRequestFileStore
    private var services: Services { store.executionServices }

    struct Services: Sendable {
        let monotonicClock: @Sendable () -> ContinuousClock.Instant
        let completeChainAddition: CompleteChainAddition
        let resolveImmediate: ResolveImmediate
        let accountAvailability: WalletAccountAvailability.Acquire
        let networkAvailability: WalletAccountAvailability.AcquireNetwork

        init(_ dependencies: ExtensionRequestFileStore.Dependencies) {
            monotonicClock = dependencies.monotonicClock
            completeChainAddition = dependencies.completeChainAddition
            resolveImmediate = dependencies.resolveImmediate
            accountAvailability = dependencies.accountAvailability
            networkAvailability = dependencies.networkAvailability
        }
    }

    enum ChainAdditionCompletion: Sendable {
        case completed
        case failed(ProviderResponseError)
        case busy
    }

    enum ApprovedCompletionAttempt: Sendable {
        case finished(ExtensionBridge.StoreMutationResult)
        case retry

        fileprivate static func storageUnavailable(for permit: ExtensionBridge.ApprovedExecutionPermit) -> Self {
            permit.claim.lifecycle.checkpointedBroadcast == nil ? .finished(.retryablePersistenceFailure) : .retry
        }
    }

    enum ImmediateResolutionError: Error {
        case unavailable
    }

    typealias CompleteChainAddition = @Sendable (ExtensionBridge.ApprovedExecutionPermit) -> ChainAdditionCompletion
    typealias ResolveImmediate = @Sendable (ImmediateResolution, SafariRequest) throws -> ResponseToExtension?

    enum ImmediateCompletionStep: Sendable {
        case completed(ExtensionBridge.StoreMutationResult)
        case needsResolution(ImmediateCompletion)
    }

    struct ImmediateCompletion: Sendable {
        fileprivate enum Ownership: Sendable {
            case pending(ExtensionRequestProfile.ReceiptIdentity?)
            case claim(ExtensionBridge.ApprovalClaim)
        }

        fileprivate let store: ExtensionRequestFileStore
        fileprivate let binding: ExtensionBridge.RequestBinding
        fileprivate let ownership: Ownership
        fileprivate let resolution: ImmediateResolution

        var requiresNetworkResolution: Bool {
            if case .ethereumChain = resolution { return true }
            return false
        }
    }

    struct ResolvedImmediateCompletion: Sendable {
        fileprivate let completion: ImmediateCompletion
        fileprivate let response: ResponseToExtension
        fileprivate let availability: CompletionAvailability?
    }

    fileprivate struct CompletionAvailability: Sendable {
        let lease: WalletAccountAvailabilityLease?
        let isBusy: Bool
    }

    struct PreparedApprovedCompletion: Sendable {
        fileprivate let store: ExtensionRequestFileStore
        fileprivate let permit: ExtensionBridge.ApprovedExecutionPermit
        fileprivate let response: ResponseToExtension
        fileprivate let availability: CompletionAvailability

        func releaseAvailability() { availability.lease?.release() }
    }

    func load(handle: RequestHandle) -> ExtensionBridge.SnapshotResult {
        store.withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { profile, index in
            guard let snapshot = self.snapshot(
                profile.state.records[index],
                request: profile.request(for: profile.state.records[index]),
                sequence: index,
                isManualSwitch: profile.state.records[index].purpose == .manualSwitch
            ) else { return .unavailable }
            return .found(snapshot)
        }
    }

    private func snapshot(
        _ record: Record,
        request: SafariRequest?,
        sequence: Int,
        isManualSwitch: Bool
    ) -> ExtensionBridge.Snapshot? {
        let state: ExtensionBridge.Snapshot.State
        var activeClaimID: UUID?
        var pendingDeadline: ContinuousClock.Instant?
        var pendingWallDeadline: Date?
        if record.state.isUncommitted {
            let instant = services.monotonicClock()
            pendingDeadline = instant + .seconds(record.remainingApprovalLifetime(at: store.continuousTime()))
            pendingWallDeadline = record.approvalCutoff
        }
        switch record.state {
        case .pending(_, let approval):
            guard let request else { return nil }
            let queuedApproval: ExtensionBridge.Snapshot.QueuedApproval
            switch approval {
            case .unowned:
                queuedApproval = .unowned
            case .delivered(let receipt):
                queuedApproval = .delivered(receipt)
            }
            state = .queued(request: request, approval: queuedApproval)
        case .claimed, .broadcastPrepared:
            guard let request else { return nil }
            if case .claimed(let id, _, _) = record.state { activeClaimID = id }
            state = .approving(
                request: request,
                nativeApproval: record.nativeApproval.map {
                    .init(receipt: $0.receipt, approvedAt: $0.approvedAt,
                          executionContext: record.nativeExecutionContext)
                }
            )
        case .completed:
            state = .responded
        }
        return ExtensionBridge.Snapshot(
            handle: record.handle,
            state: state,
            nativeDeliveryNonce: record.nativeDeliveryNonce,
            host: record.host,
            configurationKey: record.configurationKey,
            revisions: record.revisions,
            createdAt: record.createdAt,
            enqueueAttempt: record.enqueueAttempt,
            sequence: sequence,
            requestBinding: request.map { .init(record: record, request: $0) },
            activeClaimID: activeClaimID,
            pendingDeadline: pendingDeadline,
            pendingWallDeadline: pendingWallDeadline,
            isManualSwitch: isManualSwitch
        )
    }

    private func acquireOperationLeaseLocked(for record: Record) -> ExtensionBridge.OperationLease? {
        guard let lease = store.files.acquireOperationLeaseLocked(for: record.handle) else { return nil }
        if record.nonceIssuanceGeneration != nil {
            guard let held = lease.heldFileMetadata else { return nil }
            do { try store.nonceJournal.clearPreviousReservationLocked(record.handle, held: held) }
            catch { return nil }
        }
        return lease
    }

    func claim(
        handle: RequestHandle, transactionReview: ExtensionBridge.TransactionNonceReview? = nil
    ) -> ExtensionBridge.ApprovalClaimResult {
        store.withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { profile, index in
            switch profile.state.records[index].state {
            case .pending(_, let approval):
                guard case .unowned = approval else {
                    return .executing
                }
                if let transactionReview, !transactionReview.binding.matches(profile.state.records[index]) { return .missing }
                guard let lease = acquireOperationLeaseLocked(for: profile.state.records[index]),
                      let claimID = nextID(excluding: handle.token.value) else {
                    return .unavailable
                }
                guard ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                    lease.release()
                    return .missing
                }
                let start = services.monotonicClock()
                let now = store.clock()
                let parsed: SafariRequest
                let deadline: ExtensionBridge.ClaimDeadline
                switch profile.transitionExpiredPending(at: index, now: now, continuousTime: store.continuousTime(), responses: store.responses) {
                case .active(let request, let cutoff):
                    parsed = request
                    deadline = .init(now: now, cutoff: cutoff, start: start, clock: services.monotonicClock)
                case .expired:
                    lease.release()
                    guard store.writeProfileLocked(profile, failureRecovery: .readBack) else { return .unavailable }
                    store.files.removeOperationLockLocked(handle: handle)
                    return .responded
                case .unavailable:
                    lease.release()
                    return .unavailable
                }
                guard profile.state.records[index].claim(id: claimID, approval: .ordinary(deadline: deadline.wall), transactionReview: transactionReview),
                      store.writeProfileLocked(profile) else {
                    lease.release()
                    return .unavailable
                }
                return .claimed(.init(
                    record: profile.state.records[index],
                    request: parsed,
                    value: claimID,
                    lease: lease, authority: .ordinary(deadline: deadline.wall), deadline: deadline
                ))
            case .claimed, .broadcastPrepared:
                return .executing
            case .completed:
                return .responded
            }
        }
    }

    func claimNativeExecution(consent: ReviewConsent) -> ExtensionBridge.NativeExecutionClaimResult {
        let handle = consent.binding.handle
        let approvedAt = consent.approvedAt
        return store.withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { profile, index in
            switch profile.state.records[index].state {
            case .pending(_, let pendingApproval):
                guard case .delivered(let receipt) = pendingApproval,
                      receipt == consent.nativeReceipt,
                      consent.binding.matchesRequest(profile.state.records[index]) else { return .ownershipLost }
                guard consent.authorizationIsAvailable else { return .reviewRequired }
                guard consent.binding.matches(profile.state.records[index]) else { return .ownershipLost }
                let start = services.monotonicClock()
                let elapsed = store.continuousTime()
                let now = store.clock()
                guard approvedAt.timeIntervalSince1970.isFinite,
                      approvedAt >= profile.state.records[index].createdAt,
                      approvedAt <= now,
                      ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                    return .ownershipLost
                }
                if let limit = consent.nativeDeadline, profile.state.records[index].remainingApprovalLifetime(at: elapsed) > 0 {
                    let cutoff = now.addingTimeInterval(max(0, limit.remaining))
                    _ = profile.state.records[index].shortenApproval(to: cutoff, now: now, continuousTime: elapsed)
                }
                let parsedRequest: SafariRequest
                let deadline: ExtensionBridge.ClaimDeadline
                switch profile.transitionExpiredPending(at: index, now: now, continuousTime: elapsed, responses: store.responses) {
                case .active(let request, let cutoff):
                    parsedRequest = request
                    deadline = .init(now: now, cutoff: cutoff, start: start, clock: services.monotonicClock)
                case .expired:
                    return store.writeProfileLocked(profile, failureRecovery: .readBack)
                        ? .ownershipLost
                        : .unavailable
                case .unavailable:
                    return .unavailable
                }
                let approval = Record.NativeApproval(approvedAt: approvedAt, receipt: receipt)
                let executionContext = NativeExecutionContext(
                    revisions: profile.state.records[index].revisions,
                    observedAt: now,
                    executionDeadline: deadline.wall
                )
                guard let claimID = nextID(excluding: handle.token.value),
                      let lease = acquireOperationLeaseLocked(for: profile.state.records[index]) else {
                    return .unavailable
                }
                guard profile.state.records[index].claim(id: claimID, approval: .native(approval, context: executionContext)),
                      store.writeProfileLocked(profile) else {
                    lease.release()
                    return .unavailable
                }
                let claim = ExtensionBridge.ApprovalClaim(
                    record: profile.state.records[index],
                    request: parsedRequest,
                    value: claimID,
                    lease: lease,
                    authority: .native(approvedAt: approval.approvedAt, context: executionContext),
                    deadline: deadline,
                    nativeConsent: consent
                )
                return .claimed(claim)
            case .claimed, .broadcastPrepared:
                return .executing
            case .completed:
                return .responded
            }
        }
    }

    func abandon(
        claim: ExtensionBridge.ApprovalClaim,
        discardPopupNonce: Bool = false
    ) -> ExtensionBridge.StoreMutationResult {
        if discardPopupNonce, claim.replacementNonceOnAbandon != claim.replacementNonceAfterAuthenticationCancellation {
            return store.files.withLock(or: .retryablePersistenceFailure) {
                guard claim.lifecycle.isPreparing, case .ordinary = claim.authority else { return .ownershipLost }
                guard case .state(var profile) = store.recoverProfileLocked(handle: claim.handle) else {
                    return .retryablePersistenceFailure
                }
                guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                      case .claimed(let claimID, _, .ordinary) = profile.state.records[index].state,
                      claim.matches(handle: claim.handle, value: claimID) else { return .ownershipLost }
                profile.state.records[index].replacementNonce = claim.replacementNonceAfterAuthenticationCancellation
                guard profile.state.records[index].restorePendingClaim(),
                      store.writeProfileLocked(profile, failureRecovery: .readBack) else { return .retryablePersistenceFailure }
                claim.releaseUnapproved()
                store.files.removeOperationLockLocked(handle: claim.handle)
                return .persisted
            }
        }
        guard claim.lifecycle.closeUnapproved() else { return .ownershipLost }
        return recoverAbandoned(claim, pendingNonce: claim.replacementNonceOnAbandon)
    }

    func returnToReview(
        claim: ExtensionBridge.ApprovalClaim,
        consent: ReviewConsent,
        preservingReplacementNonce: Bool = false
    ) -> ExtensionBridge.StoreMutationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            guard claim.lifecycle.isPreparing, claim.lifecycle.wasNeverAuthorized,
                  claim.matchesConsent(consent) else { return .ownershipLost }
            guard case .state(var profile) = store.recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            let now = store.clock()
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                  profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: profile.state.records[index], in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  now < claim.request.admissionDeadline else { return .ownershipLost }
            if preservingReplacementNonce || profile.state.records[index].replacementNonce != nil || profile.state.records[index].claimedReviewNonce != nil {
                let replacement = ReplacementNonce(consent: consent)
                guard case .transaction(let execution) = consent.decision,
                      execution.approvedAccount == profile.state.records[index].authorizedAccount,
                      execution.nonceIsAutomatic || replacement != nil else { return .ownershipLost }
                profile.state.records[index].replacementNonce = replacement
            }
            claim.lifecycle.nativeConsent?.invalidateAuthorization()
            consent.invalidateAuthorization()
            guard profile.state.records[index].returnToReview(),
                  store.writeProfileLocked(profile, failureRecovery: .readBack) else {
                return .retryablePersistenceFailure
            }
            claim.releaseUnapproved()
            store.files.removeOperationLockLocked(handle: claim.handle)
            return .persisted
        }
    }

    func reject(
        handle: RequestHandle
    ) -> ExtensionBridge.StoreMutationResult {
        reject(handle: handle, expectedReceipt: nil)
    }

    func rejectNativeDelivery(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.StoreMutationResult {
        reject(
            handle: handle,
            expectedReceipt: .init(
                nativeDeliveryNonce: nativeDeliveryNonce,
                runtimeInstanceIdentifier: runtimeInstanceIdentifier
            )
        )
    }

    private func reject(
        handle: RequestHandle,
        expectedReceipt: ReceiptIdentity?
    ) -> ExtensionBridge.StoreMutationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            let startedAt = store.sampleTime()
            guard case .state(var profile) = store.recoverProfileLocked(handle: handle, startedAt: startedAt) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }),
                  let request = profile.request(for: profile.state.records[index]),
                  case .pending = profile.state.records[index].state,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt,
                    expected: expectedReceipt
                  ) else {
                return .ownershipLost
            }
            let response = ResponseToExtension(
                for: request,
                payload: .error(.userRejected)
            )
            guard let data = store.responses.boundedResponseData(response, request: request) else {
                return .retryablePersistenceFailure
            }
            profile.complete(at: index, response: data, date: startedAt.wall)
            return store.writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    private func boundRecordIndex(
        for binding: ExtensionBridge.RequestBinding,
        in profile: ExtensionRequestProfile.State
    ) -> Int? {
        guard let index = profile.records.firstIndex(where: { $0.handle == binding.handle }),
              binding.matches(profile.records[index]) else { return nil }
        return index
    }

    private func authorizesCurrentClaim(
        _ claim: ExtensionBridge.ApprovalClaim,
        record: Record,
        in profile: ExtensionRequestProfile.State,
        at now: Date,
        isCancelled: Bool
    ) -> Bool {
        guard case .claimed(let claimID, _, _) = record.state,
              claim.matches(handle: record.handle, value: claimID),
              claim.binding.matches(record),
              !claim.deadline.hasElapsed,
              now < record.approvalDeadline(now: now, continuousTime: store.continuousTime()),
              ExtensionRequestProfile.authorityIsCurrent(record, in: profile),
              record.authorizesExecution(authority: claim.authority, now: now, isCancelled: isCancelled)
        else { return false }
        return true
    }

    func authorize(
        claim: ExtensionBridge.ApprovalClaim,
        approval: ResolvedDappApproval
    ) -> ExtensionBridge.AuthorizeExecutionResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            guard claim.lifecycle.isPreparing, approval.authorizationIsAvailable,
                  approval.binding == claim.binding,
                  approval.approvedAt.timeIntervalSince1970.isFinite,
                  approval.nativeReceipt == claim.nativeReceipt,
                  claim.lifecycle.nativeConsent.map({ approval.sharesAuthorization(with: $0) }) ?? true
            else { return .ownershipLost }
            guard case .state(var profile) = store.recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            let now = store.clock()
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else { return .ownershipLost }
            let record = profile.state.records[index]
            guard approval.approvedAt >= record.createdAt,
                  approval.approvedAt <= now,
                  record.nativeDeliveryReceipt == claim.nativeReceipt,
                  record.claimedApproval?.authority.isWithinClaimLifetime(at: now) == true,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  )
            else { return .ownershipLost }
            if case .native(let approvedAt, _) = claim.authority,
               approvedAt != approval.approvedAt { return .ownershipLost }
            guard preflightIsCurrent(approval) else { return .preflightExpired }
            if case .signing(let account, .ethereumTransaction(let transaction, let network)) = approval.kind {
                guard let nonce = transaction.nonceValue,
                      let address = EthereumCodec.parseAddress(account.normalizedAddress) else {
                    return .ownershipLost
                }
                let latest = approval.replacementNonce
                guard transaction.nonceIsAutomatic || latest != nil else { return .ownershipLost }
                let key = EthereumNonceJournal.Key(chainID: network.network.chainId, address: address, nonce: nonce.toData(minLength: 32))
                guard let lockFile = claim.lifecycle.heldFileMetadata else { return .ownershipLost }
                do {
                    let acquired = try store.nonceJournal.reserveLocked(key: key, automatic: transaction.nonceIsAutomatic,
                        record: record, admissionDeadline: claim.request.admissionDeadline,
                        claimID: claim.lifecycle.value, held: lockFile)
                    if (!acquired || record.replacementNonce != nil || record.claimedReviewNonce != nil),
                       record.replacementNonce != latest {
                        profile.state.records[index].replacementNonce = latest
                        if !store.writeProfileLocked(profile, failureRecovery: .readBack) {
                            guard !acquired, let latest, let saved = record.replacementNonce,
                                  saved.nonce == latest.nonce, saved.networkDigest == latest.networkDigest else { return .retryablePersistenceFailure }
                        }
                    }
                    guard preflightIsCurrent(approval) else { return .preflightExpired }
                    guard acquired else { return .nonceConflict }
                } catch { return .retryablePersistenceFailure }
            }
            guard claim.allowsExecution(at: store.clock(), isCancelled: Task.isCancelled) else { return .ownershipLost }
            guard claim.lifecycle.authorize(approval, preflightIsCurrent: { self.preflightIsCurrent(approval) }) else {
                return preflightIsCurrent(approval) ? .ownershipLost : .preflightExpired
            }
            return .authorized(.init(claim: claim, approval: approval, clock: store.clock, execution: self,
                replacementNonceOnAbandon: profile.state.records[index].replacementNonce))
        }
    }

    fileprivate func preflightIsCurrent(_ approval: ResolvedDappApproval) -> Bool {
        approval.preflightIsCurrent(at: services.monotonicClock())
    }

    fileprivate func withCurrentAuthority<Result>(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        _ operation: () throws -> Result
    ) rethrows -> Result? {
        try store.files.withLockIfAvailable { () throws -> Result? in
            let claim = permit.claim
            guard case .state(let profile) = store.recoverProfileLocked(handle: claim.handle) else { return nil }
            let now = store.clock()
            guard claim.lifecycle.isSigningAuthorized(now: now),
                  let index = boundRecordIndex(for: claim.binding, in: profile.state),
                  profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: profile.state.records[index], in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  )
            else { return nil }
            return try operation()
        } ?? nil
    }

    func prepareBroadcast(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        broadcast: PreparedBroadcast
    ) -> ExtensionBridge.BroadcastPreparationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            let claim = permit.claim
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  let recovery = broadcast.recoveryCompletion(for: permit),
                  let recoveryResponse = recovery.response(for: permit),
                  let responseData = store.responses.exactResponseData(recoveryResponse) else {
                return .ownershipLost
            }
            guard case .state(var profile) = store.recoverProfileLocked(handle: permit.handle) else { return .retryablePersistenceFailure }
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else {
                return .ownershipLost
            }
            switch profile.state.records[index].state {
            case .claimed:
                let authorizationTime = store.clock()
                guard permit.isExecuting,
                      authorizesCurrentClaim(
                          claim, record: profile.state.records[index], in: profile.state,
                          at: authorizationTime, isCancelled: Task.isCancelled
                      ),
                      profile.state.records[index].prepareBroadcast(recoveryResponse: responseData) else {
                    return .ownershipLost
                }
                guard store.writeProfileLocked(profile) else { return .retryablePersistenceFailure }
            case .broadcastPrepared(let claimID, _, let existing, _):
                guard claim.matches(handle: permit.handle, value: claimID),
                      existing == responseData else { return .ownershipLost }
                guard store.files.synchronizeProfileLocked(permit.handle.profileIdentifier) else {
                    return .retryablePersistenceFailure
                }
            case .pending, .completed:
                return .ownershipLost
            }
            var nonceLock: FileHandle?
            if case .ethereum(_, let hash, _) = broadcast.transaction {
                do {
                    guard let lock = try store.files.nonceBroadcastLock(exclusive: false) else { throw CocoaError(.fileLocking) }
                    nonceLock = lock
                    try store.nonceJournal.checkpointLocked(transactionHash: hash, handle: permit.handle, claimID: claim.lifecycle.value)
                } catch {
                    guard let failure = store.nonceJournal.persistNotSubmittedLocked(transactionHash: hash, record: profile.state.records[index])
                    else { return .retryablePersistenceFailure }
                    let completion = publishCompletionLocked(profile: &profile, index: index, responseData: failure, completedAt: store.clock()) {
                        permit.releaseLease(includingCheckpoint: false)
                    }
                    switch completion {
                    case .persisted: return .notSubmitted
                    case .ownershipLost: return .ownershipLost
                    case .retryablePersistenceFailure: return .retryablePersistenceFailure
                    }
                }
            }
            guard let dispatch = permit.checkpoint(broadcast: broadcast, nonceLock: nonceLock) else { return .ownershipLost }
            return .prepared(dispatch)
        }
    }

    func abandon(permit: ExtensionBridge.ApprovedExecutionPermit, retryExpiredPreflight: Bool = false) -> ExtensionBridge.StoreMutationResult {
        if retryExpiredPreflight {
            return store.files.withLock(or: .retryablePersistenceFailure) {
                let claim = permit.claim
                guard !permit.preflightIsCurrent, claim.lifecycle.hasActiveApprovedOwnership else { return .ownershipLost }
                guard case .state(var profile) = store.recoverProfileLocked(handle: claim.handle)
                else { return .retryablePersistenceFailure }
                let now = store.clock()
                guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                      now < claim.request.admissionDeadline,
                      profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                      authorizesCurrentClaim(claim, record: profile.state.records[index], in: profile.state, at: now, isCancelled: Task.isCancelled)
                else { return .ownershipLost }
                profile.state.records[index].replacementNonce = permit.approval.replacementNonce
                guard profile.state.records[index].returnToReview(), store.writeProfileLocked(profile, failureRecovery: .readBack)
                else { return .retryablePersistenceFailure }
                permit.releaseLease()
                store.files.removeOperationLockLocked(handle: claim.handle)
                return .persisted
            }
        }
        guard permit.releaseLease(includingCheckpoint: false) else { return .ownershipLost }
        return recoverAbandoned(permit.claim, pendingNonce: permit.replacementNonceOnAbandon)
    }

    private func recoverAbandoned(
        _ claim: ExtensionBridge.ApprovalClaim,
        pendingNonce: ReplacementNonce?
    ) -> ExtensionBridge.StoreMutationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            guard case .state(let profile) = store.recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            guard let record = profile.state.records.first(where: claim.binding.matchesRequest) else { return .ownershipLost }
            switch record.state {
            case .pending:
                guard record.nativeDeliveryReceipt == claim.nativeReceipt,
                      record.replacementNonce == pendingNonce else { return .ownershipLost }
            case .completed:
                break
            case .claimed(let claimID, _, _), .broadcastPrepared(let claimID, _, _, _):
                return claim.matches(handle: record.handle, value: claimID) && claim.binding.matches(record)
                    ? .retryablePersistenceFailure
                    : .ownershipLost
            }
            return store.synchronizedMutationResultLocked(claim.handle.profileIdentifier)
        }
    }

    private func nextID(excluding value: UUID) -> UUID? {
        for _ in 0..<16 {
            let candidate = store.token()
            if candidate != value { return candidate }
        }
        return nil
    }

    func beginImmediateCompletion(
        handle: RequestHandle,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        beginImmediateCompletion(handle: handle, expectedReceipt: nil, expectedBinding: expectedBinding, resolution: resolution)
    }

    func beginNativeImmediateCompletion(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        beginImmediateCompletion(
            handle: handle,
            expectedReceipt: .init(
                nativeDeliveryNonce: nativeDeliveryNonce,
                runtimeInstanceIdentifier: runtimeInstanceIdentifier
            ),
            expectedBinding: expectedBinding,
            resolution: resolution
        )
    }

    func completeImmediate(_ completion: ImmediateCompletion) -> ExtensionBridge.StoreMutationResult {
        do {
            guard let resolved = try resolvedImmediateCompletion(completion) else { return .ownershipLost }
            return commitImmediateCompletion(resolved)
        } catch {
            return Task.isCancelled ? .ownershipLost : .retryablePersistenceFailure
        }
    }

    private func resolvedImmediateCompletion(_ completion: ImmediateCompletion) throws -> ResolvedImmediateCompletion? {
        guard completion.store === store,
              let response = try services.resolveImmediate(completion.resolution, completion.binding.request) else { return nil }
        return ResolvedImmediateCompletion(completion: completion, response: response, availability: nil)
    }

    @concurrent
    func resolveImmediateCompletion(_ completion: ImmediateCompletion) async throws -> ResolvedImmediateCompletion? {
        guard completion.store === store, !Task.isCancelled else { return nil }
        let resolved: ResolvedImmediateCompletion? = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(with: Result { try resolvedImmediateCompletion(completion) })
            }
        }
        guard let resolved else { return nil }
        return ResolvedImmediateCompletion(completion: completion, response: resolved.response,
            availability: prepareAvailability(for: resolved.response, request: completion.binding.request))
    }

    func commitImmediateCompletion(_ resolved: ResolvedImmediateCompletion) -> ExtensionBridge.StoreMutationResult {
        let completion = resolved.completion
        guard completion.store === store else {
            resolved.availability?.lease?.release()
            return .ownershipLost
        }
        defer { if case .claim(let claim) = completion.ownership { claim.releaseUnapproved() } }
        let availability = resolved.availability ?? prepareAvailability(for: resolved.response, request: completion.binding.request)
        defer { availability.lease?.release() }
        guard !Task.isCancelled else { return .ownershipLost }
        guard !availability.isBusy else { return .retryablePersistenceFailure }
        switch completion.ownership {
        case .pending(let expectedReceipt):
            return finish(binding: completion.binding, expectedReceipt: expectedReceipt, response: resolved.response,
                          availability: availability.lease)
        case .claim(let claim):
            return store.files.withLock(or: .retryablePersistenceFailure) {
                completeUnapprovedLocked(claim: claim, response: resolved.response, availability: availability.lease)
            }
        }
    }

    func beginImmediateCompletion(
        claim: ExtensionBridge.ApprovalClaim,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        guard claim.lifecycle.canCompleteUnapproved else { return .completed(.ownershipLost) }
        return .needsResolution(ImmediateCompletion(
            store: store, binding: claim.binding, ownership: .claim(claim), resolution: resolution
        ))
    }

    private func beginImmediateCompletion(
        handle: RequestHandle,
        expectedReceipt: ReceiptIdentity?,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        store.files.withLock(or: .completed(.retryablePersistenceFailure)) {
            guard !Task.isCancelled else { return .completed(.ownershipLost) }
            guard case .state(var profile) = store.reconcileProfileAuthorityLocked(handle: handle) else { return .completed(.retryablePersistenceFailure) }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .completed(.ownershipLost)
            }
            guard case .pending = profile.state.records[index].state,
                  expectedBinding?.matches(profile.state.records[index]) != false,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt,
                    expected: expectedReceipt
                  ) else {
                return .completed(.ownershipLost)
            }
            let request: SafariRequest
            switch profile.transitionExpiredPending(
                at: index,
                now: store.clock(), continuousTime: store.continuousTime(), responses: store.responses
            ) {
            case .active(let activeRequest, _):
                request = activeRequest
            case .expired:
                return .completed(store.writeProfileLocked(profile)
                    ? .ownershipLost
                    : .retryablePersistenceFailure)
            case .unavailable:
                return .completed(.retryablePersistenceFailure)
            }
            guard ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                return .completed(.ownershipLost)
            }
            let completion = ImmediateCompletion(
                store: store,
                binding: .init(record: profile.state.records[index], request: request),
                ownership: .pending(expectedReceipt),
                resolution: resolution
            )
            if completion.requiresNetworkResolution { return .needsResolution(completion) }
            do {
                guard let resolved = try resolvedImmediateCompletion(completion) else { return .completed(.ownershipLost) }
                return .completed(finishPendingLocked(profile: &profile, index: index, response: resolved.response))
            } catch {
                return .completed(Task.isCancelled ? .ownershipLost : .retryablePersistenceFailure)
            }
        }
    }

    private func finish(
        binding: ExtensionBridge.RequestBinding,
        expectedReceipt: ReceiptIdentity?,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?
    ) -> ExtensionBridge.StoreMutationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            guard !Task.isCancelled else { return .ownershipLost }
            guard case .state(var profile) = store.reconcileProfileAuthorityLocked(handle: binding.handle) else { return .retryablePersistenceFailure }
            guard let index = boundRecordIndex(for: binding, in: profile.state),
                  case .pending = profile.state.records[index].state,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt, expected: expectedReceipt
                  ) else { return .ownershipLost }
            return finishPendingLocked(profile: &profile, index: index, response: response, availability: availability)
        }
    }

    private func finishPendingLocked(
        profile: inout ExtensionRequestProfile,
        index: Int,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease? = nil
    ) -> ExtensionBridge.StoreMutationResult {
        guard !Task.isCancelled else { return .ownershipLost }
        guard let request = profile.request(for: profile.state.records[index]) else { return .retryablePersistenceFailure }
        let response = checkedResponse(response, request: request, availability: availability)
        let responseData = store.responses.boundedResponseData(response, request: request)
        let now = store.clock()
        switch profile.transitionExpiredPending(at: index, now: now, continuousTime: store.continuousTime(), responses: store.responses) {
        case .active: break
        case .expired:
            return store.writeProfileLocked(profile) ? .ownershipLost : .retryablePersistenceFailure
        case .unavailable: return .retryablePersistenceFailure
        }
        guard let responseData else { return .retryablePersistenceFailure }
        guard !Task.isCancelled,
              ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state),
              profile.applyAuthorityEffect(response, record: profile.state.records[index], now: now, responses: store.responses) else { return .ownershipLost }
        profile.complete(at: index, response: responseData, date: now)
        return store.writeProfileLocked(profile, failureRecovery: .readBack)
            ? .persisted
            : .retryablePersistenceFailure
    }

    func attemptCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) -> ApprovedCompletionAttempt {
        guard let prepared = preparedApprovedCompletion(permit: permit, result: result) else { return .finished(.ownershipLost) }
        return attemptCompletion(prepared)
    }

    @concurrent
    func prepareApprovedCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) async -> PreparedApprovedCompletion? {
        preparedApprovedCompletion(permit: permit, result: result)
    }

    private func preparedApprovedCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) -> PreparedApprovedCompletion? {
        guard let response = result.response(for: permit) else { return nil }
        let network: EthereumNetwork?
        if case .accountSelection(_, let selection) = permit.approval.kind, case .accounts = response.mutation {
            network = selection.network
        } else {
            network = nil
        }
        return PreparedApprovedCompletion(store: store, permit: permit, response: response,
            availability: prepareAvailability(for: response, request: permit.request, network: network))
    }

    func attemptCompletion(_ prepared: PreparedApprovedCompletion) -> ApprovedCompletionAttempt {
        defer { prepared.releaseAvailability() }
        guard prepared.store === store else { return .finished(.ownershipLost) }
        let permit = prepared.permit
        let availability = prepared.availability
        let attempt: ApprovedCompletionAttempt = store.files.withExistingStoreLock(
            unavailable: .storageUnavailable(for: permit),
            missing: prepared.response.provider == .ethereum && permit.claim.lifecycle.checkpointedBroadcast != nil ? .retry : .finished(.ownershipLost),
            busy: .retry, withoutProfileDirectory: { status in
                let result: ApprovedCompletionAttempt = status == .missing ? .finished(.ownershipLost) : .storageUnavailable(for: permit)
                return self.completeWithoutProfileLocked(permit: permit, response: prepared.response, otherwise: result)
            }
        ) {
            completeApprovedLocked(permit: permit, response: prepared.response,
                                   availability: availability.lease, availabilityBusy: availability.isBusy)
        }
        if case .finished = attempt { permit.releaseLease() }
        return attempt
    }

    private func completeUnapprovedLocked(
        claim: ExtensionBridge.ApprovalClaim,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?
    ) -> ExtensionBridge.StoreMutationResult {
        guard claim.lifecycle.wasNeverAuthorized else { return .ownershipLost }
        if claim.lifecycle.isClosed {
            return observeClosedCompletionLocked(binding: claim.binding)
        }
        guard case .state(var profile) = store.recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
        guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else { return .ownershipLost }
        let record = profile.state.records[index]
        switch record.state {
        case .claimed:
            let now = store.clock()
            guard claim.lifecycle.isPreparing,
                  record.nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  let request = profile.request(for: record) else { return .ownershipLost }
            let response = checkedResponse(response, request: request, availability: availability)
            let completedAt = store.clock()
            guard claim.lifecycle.isPreparing,
                  authorizesCurrentClaim(claim, record: record, in: profile.state,
                                         at: completedAt, isCancelled: Task.isCancelled),
                  let responseData = store.responses.boundedResponseData(response, request: request),
                  profile.applyAuthorityEffect(response, record: record, now: completedAt, responses: store.responses) else { return .ownershipLost }
            return publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: completedAt) {
                claim.lifecycle.closeUnapproved()
            }
        case .completed:
            return store.synchronizedMutationResultLocked(claim.handle.profileIdentifier)
        case .pending, .broadcastPrepared:
            return .ownershipLost
        }
    }

    private func completeWithoutProfileLocked(
        permit: ExtensionBridge.ApprovedExecutionPermit, response: ResponseToExtension, otherwise result: ApprovedCompletionAttempt
    ) -> ApprovedCompletionAttempt {
        let claim = permit.claim
        guard claim.lifecycle.checkpointedBroadcast != nil, response.provider == .ethereum,
              let data = store.responses.boundedResponseData(response, request: permit.request),
              let settlement = broadcastSettlement(response, data: data, permit: permit) else { return result }
        do {
            guard try store.nonceJournal.settleVerifiedBroadcastLocked(settlement, handle: claim.handle, fingerprint: claim.binding.fingerprint)
            else { return result }
        } catch { return .retry }
        if case .finished = result, permit.releaseLease() { store.files.removeOperationLockLocked(handle: claim.handle) }
        return result
    }

    private func completeApprovedLocked(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?,
        availabilityBusy: Bool
    ) -> ApprovedCompletionAttempt {
        let claim = permit.claim
        if claim.lifecycle.isClosed {
            return .finished(observeClosedCompletionLocked(binding: claim.binding))
        }
        var profile: ExtensionRequestProfile
        switch store.recoverProfileLocked(profileIdentifier: claim.handle.profileIdentifier) {
        case .state(let recovered): profile = recovered
        case .unavailable: return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .storageUnavailable(for: permit))
        case .missing, .corrupt: return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .finished(.retryablePersistenceFailure))
        }
        guard let index = profile.state.records.firstIndex(where: claim.binding.matchesRequest) else {
            return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .finished(.ownershipLost))
        }
        var record = profile.state.records[index]
        if profile.deferredEthereumRequests.contains(claim.handle) {
            guard let checkpoint = claim.lifecycle.checkpointedBroadcast else { return .finished(.retryablePersistenceFailure) }
            guard profile.ethereumRequestsWithoutEvidence.contains(claim.handle) else { return .retry }
            guard case .ethereum = checkpoint.transaction, let payload = record.state.request,
                  let fallback = checkpoint.recoveryCompletion(for: permit)?.response(for: permit),
                  let data = store.responses.exactResponseData(fallback) else { return .finished(.ownershipLost) }
            switch record.state {
            case .pending, .claimed:
                record.state = .broadcastPrepared(claimID: claim.lifecycle.value, request: payload,
                    recoveryResponse: data, approval: record.claimedApproval?.broadcast ?? .ordinary)
            case .broadcastPrepared(let claimID, _, let recovery, _):
                guard claimID == claim.lifecycle.value, recovery == data else { return .finished(.ownershipLost) }
            case .completed: return .finished(.ownershipLost)
            }
        }
        switch record.state {
        case .claimed:
            let now = store.clock()
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  permit.isExecuting,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  let request = profile.request(for: record) else { return .finished(.ownershipLost) }
            guard !availabilityBusy else { return .retry }
            var response = checkedResponse(response, request: request, availability: availability)
            guard claim.lifecycle.hasActiveApprovedOwnership, permit.isExecuting,
                  authorizesCurrentClaim(claim, record: record, in: profile.state,
                                         at: store.clock(), isCancelled: Task.isCancelled) else { return .finished(.ownershipLost) }
            if response.addsEthereumChain {
                switch services.completeChainAddition(permit) {
                case .completed: break
                case .busy: return .retry
                case .failed(let error):
                    guard let failure = ApprovedCompletion.failure(
                        error, permit: permit
                    )?.response(for: permit) else { return .finished(.ownershipLost) }
                    response = failure
                }
            }
            let completedAt = store.clock()
            guard let responseData = store.responses.boundedResponseData(response, request: request),
                  profile.applyAuthorityEffect(response, record: record, now: completedAt, responses: store.responses) else { return .finished(.ownershipLost) }
            return .finished(publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: completedAt) {
                permit.releaseLease()
            })
        case .broadcastPrepared(let claimID, _, let recoveryResponse, _):
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  claim.matches(handle: record.handle, value: claimID),
                  let request = profile.request(for: record),
                  let responseData = store.responses.boundedResponseData(
                      response, request: request, recoveryResponseData: recoveryResponse
                  ) else { return .finished(.ownershipLost) }
            if request.provider == .ethereum, claim.lifecycle.checkpointedBroadcast != nil {
                guard let settlement = broadcastSettlement(response, data: responseData, permit: permit) else { return .retry }
                if !store.nonceJournal.settleLocked(settlement, handle: permit.handle, fingerprint: permit.claim.binding.fingerprint) {
                    profile.complete(at: index, response: responseData, date: store.clock())
                    return savePendingSettlementLocked(settlement, in: &profile, at: index, permit: permit)
                }
            }
            return .finished(publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: store.clock()) {
                permit.releaseLease()
            })
        case .completed(_, let stored, _):
            var noncePersisted = false
            if claim.lifecycle.checkpointedBroadcast != nil, response.provider == .ethereum {
                guard let data = store.responses.boundedResponseData(response, request: permit.request),
                      let settlement = broadcastSettlement(response, data: data, permit: permit, published: stored) else { return .retry }
                noncePersisted = store.nonceJournal.settleLocked(settlement, handle: permit.handle, fingerprint: permit.claim.binding.fingerprint)
                if !noncePersisted {
                    guard let terminal = ExtensionRequestProfileCodec.decodeResponseData(stored, id: record.id),
                          settlement.matches(terminal, encoded: stored) else { return .retry }
                    return savePendingSettlementLocked(settlement, in: &profile, at: index, permit: permit)
                }
            }
            guard store.files.synchronizeProfileLocked(claim.handle.profileIdentifier) else {
                return noncePersisted ? .finished(.retryablePersistenceFailure) : .storageUnavailable(for: permit)
            }
            if permit.releaseLease() { store.files.removeOperationLockLocked(handle: record.handle) }
            return .finished(.persisted)
        case .pending:
            return .finished(.ownershipLost)
        }
    }

    private func savePendingSettlementLocked(_ settlement: EthereumNonceJournal.Settlement,
                                             in profile: inout ExtensionRequestProfile, at index: Int,
                                             permit: ExtensionBridge.ApprovedExecutionPermit) -> ApprovedCompletionAttempt {
        if let stored = profile.state.records[index].pendingEthereumSettlement {
            guard stored.settlement == settlement, store.files.synchronizeProfileLocked(permit.handle.profileIdentifier) else { return .retry }
        } else {
            guard let uptime = try? store.nonceJournal.currentUptime() else { return .retry }
            profile.state.records[index].pendingEthereumSettlement = .init(settlement: settlement, protectedAtUptime: uptime)
            guard store.writeProfileLocked(profile, failureRecovery: .readBack) else { return .retry }
        }
        if permit.releaseLease() { store.files.removeOperationLockLocked(handle: permit.handle) }
        return .finished(.persisted)
    }

    private func broadcastSettlement(_ response: ResponseToExtension, data: Data, permit: ExtensionBridge.ApprovedExecutionPermit,
                                     checkpoint: PreparedBroadcast? = nil, published: Data? = nil) -> EthereumNonceJournal.Settlement? {
        guard let checkpoint = checkpoint ?? permit.claim.lifecycle.checkpointedBroadcast, checkpoint.executionID == permit.executionID,
              case .ethereum(_, let expectedHash, _) = checkpoint.transaction,
              let hash = WalletEncoding.hexData(expectedHash), hash.count == 32 else { return nil }
        let outcome: EthereumNonceJournal.Settlement.Outcome
        switch response.payload {
        case .result(.string(let result)) where WalletEncoding.hexData(result) == hash: outcome = .accepted
        case .result: return nil
        case .error where response.ethereumSubmissionRuledOut:
            guard let rejection = store.responses.journalRejectionData(response, responseData: data) else { return nil }
            outcome = .rejected(rejection, fullResponseDigest: rejection == data ? nil : Data(SHA256.hash(data: data)))
        case .error: outcome = .uncertain
        }
        var settlement = EthereumNonceJournal.Settlement(claimID: permit.claim.lifecycle.value,
            admissionDeadline: permit.request.admissionDeadline, transactionHash: hash, outcome: outcome)
        if let published, let timeout = checkpoint.recoveryCompletion(for: permit)?.response(for: permit),
           store.responses.exactResponseData(timeout) == published {
            settlement.unknownResponseDigest = Data(SHA256.hash(data: published))
        } else if outcome == .uncertain, published == nil || published == data {
            settlement.unknownResponseDigest = Data(SHA256.hash(data: data))
        }
        return settlement
    }

    @concurrent
    fileprivate func settleLateResult(_ result: ApprovedCompletion, dispatch: ExtensionBridge.BroadcastDispatchPermit) async {
        let permit = dispatch.approvedPermit
        guard case .ethereum = dispatch.broadcast.transaction, let response = result.response(for: permit),
              let data = store.responses.boundedResponseData(response, request: permit.request),
              let settlement = broadcastSettlement(response, data: data, permit: permit, checkpoint: dispatch.broadcast)
        else { return }
        guard settlement.outcome != .uncertain,
              let timeout = dispatch.broadcast.recoveryCompletion(for: permit)?.response(for: permit),
              let timeoutData = store.responses.exactResponseData(timeout) else { return }
        let binding = permit.claim.binding
        func settleJournal(_ value: EthereumNonceJournal.Settlement) -> Bool? {
            try? store.nonceJournal.settleVerifiedBroadcastLocked(value, handle: binding.handle, fingerprint: binding.fingerprint)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(ExtensionBridge.executionLifetime))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let finished = store.files.withExistingStoreLock(unavailable: false, missing: false, withoutProfileDirectory: { _ in settleJournal(settlement) != nil }) {
                guard case .state(var profile) = store.observeProfileLocked(profileIdentifier: binding.handle.profileIdentifier),
                      let index = profile.state.records.firstIndex(where: binding.matchesRequest),
                      profile.state.records[index].nonceIssuanceGeneration != nil,
                      case .completed(_, let stored, _) = profile.state.records[index].state
                else { return settleJournal(settlement) != nil }
                var confirmed = settlement
                let prior = profile.state.records[index].pendingEthereumSettlement?.settlement
                let digest = Data(SHA256.hash(data: stored))
                let matchesPrior = prior?.outcome == .uncertain && prior?.unknownResponseDigest == digest &&
                    prior?.claimID == settlement.claimID && prior?.transactionHash == settlement.transactionHash &&
                    prior?.admissionDeadline == settlement.admissionDeadline
                if matchesPrior || stored == timeoutData { confirmed.unknownResponseDigest = digest }
                let journal = settleJournal(confirmed)
                if journal == true { return true }
                if let prior {
                    if prior == confirmed { return store.files.synchronizeProfileLocked(binding.handle.profileIdentifier) }
                    guard matchesPrior else { return journal != nil }
                } else {
                    guard journal == nil, stored == timeoutData else { return journal != nil }
                }
                guard let uptime = try? store.nonceJournal.currentUptime() else { return false }
                profile.state.records[index].pendingEthereumSettlement = .init(settlement: confirmed, protectedAtUptime: uptime)
                return store.writeProfileLocked(profile, failureRecovery: .readBack)
            }
            if finished { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func observeClosedCompletionLocked(
        binding: ExtensionBridge.RequestBinding
    ) -> ExtensionBridge.StoreMutationResult {
        guard case .state(let profile) = store.observeProfileLocked(profileIdentifier: binding.handle.profileIdentifier) else { return .retryablePersistenceFailure }
        guard let index = boundRecordIndex(for: binding, in: profile.state),
              case .completed = profile.state.records[index].state else { return .ownershipLost }
        return store.synchronizedMutationResultLocked(binding.handle.profileIdentifier)
    }

    private func publishCompletionLocked(
        profile: inout ExtensionRequestProfile,
        index: Int,
        responseData: Data,
        completedAt: Date,
        closeOwnership: () -> Bool
    ) -> ExtensionBridge.StoreMutationResult {
        profile.complete(at: index, response: responseData, date: completedAt)
        guard closeOwnership() else { return .ownershipLost }
        guard store.writeProfileLocked(profile) else { return .retryablePersistenceFailure }
        store.files.removeOperationLockLocked(handle: profile.state.records[index].handle)
        return .persisted
    }

    private func accountsRequiringAvailability(
        for response: ResponseToExtension,
        request: SafariRequest
    ) -> Set<WalletAccountDescriptor>? {
        switch response.mutation {
        case .accounts:
            return Set(response.approvedAccounts)
        case .ethereumChain(let chainID):
            guard case .ethereum(let body) = request.body,
                  body.method == .switchEthereumChain,
                  chainID != request.authorizedEthereumChainId else { return [] }
            guard let account = request.authorizedAccount else { return body.address.isEmpty ? [] : nil }
            guard account.coin == .ethereum,
                  body.address.isEmpty || account.normalizedAddress == WalletCoin.ethereum.normalizedAddress(body.address) else { return nil }
            return [account]
        case .revokeSolana, .none:
            return []
        }
    }

    private func acquireAvailability(
        for response: ResponseToExtension,
        request: SafariRequest
    ) throws(WalletAccountAvailability.AcquisitionError) -> WalletAccountAvailabilityLease? {
        guard let accounts = accountsRequiringAvailability(for: response, request: request),
              !accounts.isEmpty else { return nil }
        return try services.accountAvailability(accounts)
    }

    private func prepareAvailability(
        for response: ResponseToExtension,
        request: SafariRequest,
        network: EthereumNetwork? = nil
    ) -> CompletionAvailability {
        guard !Task.isCancelled else { return CompletionAvailability(lease: nil, isBusy: false) }
        do {
            let lease = try acquireAvailability(for: response, request: request)
            guard !Task.isCancelled else {
                lease?.release()
                return CompletionAvailability(lease: nil, isBusy: false)
            }
            guard let network, let lease else { return CompletionAvailability(lease: lease, isBusy: false) }
            guard let route = try services.networkAvailability(network) else {
                lease.release()
                return CompletionAvailability(lease: nil, isBusy: false)
            }
            return CompletionAvailability(lease: .init(validate: { lease.isValid && route.isValid },
                release: { route.release(); lease.release() }), isBusy: false)
        } catch {
            return CompletionAvailability(lease: nil, isBusy: !Task.isCancelled)
        }
    }

    private func checkedResponse(
        _ response: ResponseToExtension,
        request: SafariRequest,
        availability: WalletAccountAvailabilityLease?
    ) -> ResponseToExtension {
        guard let accounts = accountsRequiringAvailability(for: response, request: request),
              accounts.isEmpty || availability?.isValid == true else {
            return ResponseToExtension(for: request, error: .init(messageKey: .failedToLoad))
        }
        return response
    }
}

extension ExtensionBridge {
    struct RequestBinding: Equatable, Sendable {
        let handle: RequestHandle
        let request: SafariRequest
        let replacementNonce: ReplacementNonce?
        fileprivate let fingerprint: Data
        fileprivate let authority: RequestAuthorityVersion

        fileprivate init(record: ExtensionRequestProfile.Record, request: SafariRequest) {
            handle = record.handle
            self.request = request
            replacementNonce = record.boundReplacementNonce
            fingerprint = record.requestFingerprint
            authority = record.authority
        }

        fileprivate func matchesRequest(_ record: ExtensionRequestProfile.Record) -> Bool {
            handle == record.handle && fingerprint == record.requestFingerprint && authority == record.authority
        }

        fileprivate func matches(_ record: ExtensionRequestProfile.Record) -> Bool {
            matchesRequest(record) && (!record.state.isActive || replacementNonce == record.boundReplacementNonce)
        }

        func matchesRequestAndAuthority(_ other: Self) -> Bool {
            handle == other.handle && fingerprint == other.fingerprint && authority == other.authority
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.matchesRequestAndAuthority(rhs) && lhs.replacementNonce == rhs.replacementNonce
        }
    }

    fileprivate final class ExecutionLifecycle: Sendable {
        private enum AuthorizationStage { case before, after }
        private enum DispatchSlot { case ready, consumed }
        private enum Phase {
            case claimed, preparing, authorized, executing
            case checkpointed(PreparedBroadcast, DispatchSlot, BroadcastDispatchPermit.Lease)
            case closed(AuthorizationStage)
        }
        private enum SigningSlot {
            case unissued, ready, signing, used, finished
        }

        let binding: RequestBinding
        let authority: ExecutionAuthority
        let deadline: ClaimDeadline
        let value: UUID
        let nativeReceipt: NativeDeliveryReceipt?
        let nativeConsent: ReviewConsent?
        let executionID = UUID()
        let signingDeadline: Date
        let replacementNonceOnAbandon: ReplacementNonce?
        private let lease: OperationLease
        var heldFileMetadata: FileDescriptorMetadata? { lease.heldFileMetadata }
        private struct State {
            var phase = Phase.claimed
            var signing = SigningSlot.unissued
        }
        private let state = Mutex(State())

        init(
            record: ExtensionRequestProfile.Record,
            request: SafariRequest,
            value: UUID,
            lease: OperationLease,
            authority: ExecutionAuthority,
            deadline: ClaimDeadline,
            nativeConsent: ReviewConsent?
        ) {
            binding = .init(record: record, request: request)
            replacementNonceOnAbandon = record.replacementNonce
            self.authority = authority
            self.deadline = deadline
            self.nativeConsent = nativeConsent
            self.value = value
            self.lease = lease
            nativeReceipt = record.nativeDeliveryReceipt
            signingDeadline = authority.signingDeadline(for: request)
        }

        var isPreparing: Bool {
            state.withLock { state in
                if case .preparing = state.phase { return true }
                return false
            }
        }

        var wasNeverAuthorized: Bool {
            state.withLock { state in
                switch state.phase {
                case .claimed, .preparing, .closed(.before): true
                case .authorized, .executing, .checkpointed, .closed(.after): false
                }
            }
        }

        var canCompleteUnapproved: Bool {
            state.withLock { state in
                switch state.phase {
                case .preparing, .closed(.before): true
                case .claimed, .authorized, .executing, .checkpointed, .closed(.after): false
                }
            }
        }

        var hasActiveApprovedOwnership: Bool {
            state.withLock { state in
                switch state.phase {
                case .authorized, .executing, .checkpointed: true
                case .claimed, .preparing, .closed: false
                }
            }
        }

        var checkpointedBroadcast: PreparedBroadcast? {
            state.withLock { state in
                guard case .checkpointed(let broadcast, _, _) = state.phase else { return nil }
                return broadcast
            }
        }

        var isClosed: Bool {
            state.withLock { state in
                if case .closed = state.phase { return true }
                return false
            }
        }

        func adoptForExecution() -> Bool {
            state.withLock { state in
                guard case .claimed = state.phase else { return false }
                state.phase = .preparing
                return true
            }
        }

        func authorize(_ approval: ResolvedDappApproval, preflightIsCurrent: () -> Bool) -> Bool {
            state.withLock { state in
                guard case .preparing = state.phase, preflightIsCurrent(), approval.consumeAuthorization() else { return false }
                state.phase = .authorized
                return true
            }
        }

        func consumeExecution(now: Date) -> Bool {
            state.withLock { state in
                guard case .authorized = state.phase, executionTimeIsCurrent(now) else { return false }
                state.phase = .executing
                return true
            }
        }

        func isExecuting(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase else { return false }
                return executionTimeIsCurrent(now)
            }
        }

        func canRetryCompletion(now: Date) -> Bool {
            state.withLock { state in
                switch state.phase {
                case .executing: executionTimeIsCurrent(now)
                case .checkpointed, .closed(.after): true
                case .claimed, .preparing, .authorized, .closed(.before): false
                }
            }
        }

        private func executionTimeIsCurrent(_ now: Date) -> Bool {
            !deadline.hasElapsed && authority.isWithinExecutionWindow(at: now)
        }

        private func signingTimeIsCurrent(_ now: Date) -> Bool {
            now < signingDeadline && executionTimeIsCurrent(now)
        }

        func issueSigningOperation(now: Date) -> Bool {
            state.withLock { state in
                guard signingTimeIsCurrent(now), case .unissued = state.signing else { return false }
                switch state.phase {
                case .authorized, .executing:
                    state.signing = .ready
                    return true
                case .claimed, .preparing, .checkpointed, .closed:
                    return false
                }
            }
        }

        func beginSigningAttempt(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now),
                      case .ready = state.signing else { return false }
                state.signing = .signing
                return true
            }
        }

        func consumeSigningUse(now: Date, preflightIsCurrent: () -> Bool) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now), preflightIsCurrent(),
                      case .signing = state.signing else { return false }
                state.signing = .used
                return true
            }
        }

        func finishSigningAttempt() {
            state.withLock { state in
                switch state.signing {
                case .ready, .signing, .used:
                    state.signing = .finished
                case .unissued, .finished:
                    break
                }
            }
        }

        func isSigningAttemptCurrent(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now) else { return false }
                switch state.signing {
                case .signing, .used: return true
                case .unissued, .ready, .finished: return false
                }
            }
        }

        func isSigningAuthorized(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase else { return false }
                return signingTimeIsCurrent(now)
            }
        }

        func checkpoint(broadcast: PreparedBroadcast, nonceLock: FileHandle?) -> Bool {
            state.withLock { state in
                switch state.phase {
                case .executing:
                    state.phase = .checkpointed(broadcast, .ready, .init(nonceLock: nonceLock))
                    return true
                case .checkpointed(let checkpointed, _, _):
                    return checkpointed.hasSameIdentity(as: broadcast)
                case .claimed, .preparing, .authorized, .closed:
                    return false
                }
            }
        }

        func consumeDispatch(broadcast: PreparedBroadcast) -> BroadcastDispatchPermit.Lease? {
            state.withLock { state in
                guard case .checkpointed(let checkpointed, .ready, let lease) = state.phase,
                      checkpointed.hasSameIdentity(as: broadcast) else { return nil }
                state.phase = .checkpointed(checkpointed, .consumed, lease)
                return lease
            }
        }

        @discardableResult
        func closeUnapproved() -> Bool {
            let closed = state.withLock { state in
                switch state.phase {
                case .claimed, .preparing:
                    state.phase = .closed(.before)
                    return true
                case .authorized, .executing, .checkpointed, .closed:
                    return false
                }
            }
            if closed { lease.release() }
            return closed
        }

        @discardableResult
        func closeApproved(includingCheckpoint: Bool = true) -> Bool {
            let closed = state.withLock { state in
                switch state.phase {
                case .authorized, .executing:
                    state.phase = .closed(.after)
                    return true
                case .checkpointed where includingCheckpoint:
                    state.phase = .closed(.after)
                    return true
                case .claimed, .preparing, .checkpointed, .closed:
                    return false
                }
            }
            if closed { lease.release() }
            return closed
        }

        deinit { lease.release() }
    }

    struct ApprovalClaim: Equatable, Sendable {
        fileprivate let lifecycle: ExecutionLifecycle
        var claimID: UUID { lifecycle.value }

        var binding: RequestBinding { lifecycle.binding }
        var replacementNonceOnAbandon: ReplacementNonce? { lifecycle.replacementNonceOnAbandon }
        var replacementNonceAfterAuthenticationCancellation: ReplacementNonce? {
            binding.replacementNonce?.popupDraft == nil ? binding.replacementNonce : nil
        }
        var handle: RequestHandle { binding.handle }
        var request: SafariRequest { binding.request }
        var authority: ExecutionAuthority { lifecycle.authority }
        var deadline: ClaimDeadline { lifecycle.deadline }
        var executionDeadline: Date { deadline.wall }
        fileprivate var nativeReceipt: NativeDeliveryReceipt? { lifecycle.nativeReceipt }

        fileprivate init(
            record: ExtensionRequestProfile.Record,
            request: SafariRequest,
            value: UUID,
            lease: OperationLease,
            authority: ExecutionAuthority,
            deadline: ClaimDeadline,
            nativeConsent: ReviewConsent? = nil
        ) {
            lifecycle = ExecutionLifecycle(
                record: record, request: request, value: value, lease: lease, authority: authority,
                deadline: deadline, nativeConsent: nativeConsent
            )
        }

        func allowsExecution(at now: Date, isCancelled: Bool) -> Bool {
            !deadline.hasElapsed && authority.allowsExecution(at: now, isCancelled: isCancelled)
        }

        fileprivate func matches(handle: RequestHandle, value: UUID) -> Bool {
            self.handle == handle && lifecycle.value == value
        }

        func matchesConsent(_ consent: ReviewConsent) -> Bool {
            guard binding == consent.binding, nativeReceipt == consent.nativeReceipt else { return false }
            if case .native(let approvedAt, _) = authority {
                return approvedAt == consent.approvedAt &&
                    lifecycle.nativeConsent?.sharesAuthorization(with: consent) == true
            }
            return true
        }

        func adoptForExecution() -> Bool { lifecycle.adoptForExecution() }
        func releaseUnapproved() { lifecycle.closeUnapproved() }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.lifecycle === rhs.lifecycle }
    }

    final class ApprovedExecutionPermit: Equatable, Sendable {
        fileprivate let claim: ApprovalClaim
        fileprivate let replacementNonceOnAbandon: ReplacementNonce?
        let approval: ResolvedDappApproval
        fileprivate let execution: ExtensionRequestExecution
        private let clock: @Sendable () -> Date

        var executionID: UUID { claim.lifecycle.executionID }
        var signingDeadline: Date { claim.lifecycle.signingDeadline }
        var handle: RequestHandle { claim.handle }
        var request: SafariRequest { claim.request }
        var authority: ExecutionAuthority { claim.authority }
        var executionDeadline: Date { claim.executionDeadline }

        fileprivate init(
            claim: ApprovalClaim,
            approval: ResolvedDappApproval,
            clock: @escaping @Sendable () -> Date,
            execution: ExtensionRequestExecution,
            replacementNonceOnAbandon: ReplacementNonce?
        ) {
            self.claim = claim
            self.replacementNonceOnAbandon = replacementNonceOnAbandon
            self.approval = approval
            self.clock = clock
            self.execution = execution
        }

        // The callback runs under the authority file lock and must not reenter the bridge or mutate wallet source.
        func withCurrentAuthority<Result>(_ operation: () throws -> Result) rethrows -> Result? {
            try execution.withCurrentAuthority(permit: self, operation)
        }

        func consumeExecution() -> Bool { claim.lifecycle.consumeExecution(now: clock()) }
        var isExecuting: Bool { claim.lifecycle.isExecuting(now: clock()) }
        var preflightIsCurrent: Bool { execution.preflightIsCurrent(approval) }
        func allowsExecution(at now: Date, isCancelled: Bool) -> Bool {
            claim.allowsExecution(at: now, isCancelled: isCancelled)
        }
        var canRetryCompletion: Bool { claim.lifecycle.canRetryCompletion(now: clock()) }
        @discardableResult
        func releaseLease(includingCheckpoint: Bool = true) -> Bool {
            guard claim.lifecycle.closeApproved(includingCheckpoint: includingCheckpoint) else { return false }
            AuthorityExecutionHooks.emit(.init(.executionReleased, context: .init(permit: self)))
            return true
        }
        func issueSigningOperation() -> Bool { preflightIsCurrent && claim.lifecycle.issueSigningOperation(now: clock()) }
        func beginSigningAttempt() -> Bool { preflightIsCurrent && claim.lifecycle.beginSigningAttempt(now: clock()) }
        func consumeSigningUse() -> Bool { claim.lifecycle.consumeSigningUse(now: clock(), preflightIsCurrent: { self.preflightIsCurrent }) }
        func finishSigningAttempt() { claim.lifecycle.finishSigningAttempt() }
        var isSigningAttemptCurrent: Bool { claim.lifecycle.isSigningAttemptCurrent(now: clock()) }
        var isSigningAuthorized: Bool { claim.lifecycle.isSigningAuthorized(now: clock()) }

        fileprivate func checkpoint(broadcast: PreparedBroadcast, nonceLock: FileHandle?) -> BroadcastDispatchPermit? {
            guard claim.lifecycle.checkpoint(broadcast: broadcast, nonceLock: nonceLock) else { return nil }
            return BroadcastDispatchPermit(broadcast: broadcast, approvedPermit: self)
        }

        deinit { releaseLease() }

        static func == (lhs: ApprovedExecutionPermit, rhs: ApprovedExecutionPermit) -> Bool { lhs === rhs }
    }

    final class BroadcastDispatchPermit: Equatable, Sendable {
        struct Lease: Sendable {
            fileprivate let nonceLock: FileHandle?
        }

        let broadcast: PreparedBroadcast
        let approvedPermit: ApprovedExecutionPermit

        fileprivate init(broadcast: PreparedBroadcast, approvedPermit: ApprovedExecutionPermit) {
            self.broadcast = broadcast
            self.approvedPermit = approvedPermit
        }

        func consume() -> Lease? {
            approvedPermit.claim.lifecycle.consumeDispatch(broadcast: broadcast)
        }

        func settleLateResult(_ result: ApprovedCompletion) async {
            await approvedPermit.execution.settleLateResult(result, dispatch: self)
        }

        static func == (lhs: BroadcastDispatchPermit, rhs: BroadcastDispatchPermit) -> Bool {
            lhs.approvedPermit == rhs.approvedPermit && lhs.broadcast.hasSameIdentity(as: rhs.broadcast)
        }
    }
}

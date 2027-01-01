import CryptoKit
import Foundation
import WalletDomain

extension ExtensionRequestProfile {
    struct Record: Sendable {
        enum Purpose: String, Codable, Sendable {
            case ordinary, manualSwitch, broadcast, networkAddition

            init(provider: InpageProvider, name: String) {
                switch (provider, name) {
                case (.unknown, "switchAccount"), (.multiple, "switchAccount"): self = .manualSwitch
                case _ where WireProtocol.isBroadcastRequest(provider: provider.rawValue, method: name): self = .broadcast
                case (.ethereum, "addEthereumChain"): self = .networkAddition
                default: self = .ordinary
                }
            }
        }

        var phase: RequestPhase {
            switch state {
            case .pending: .queued
            case .claimed, .broadcastPrepared: .approving
            case .completed: .responded
            }
        }

        struct NativeApproval: Codable, Sendable {
            let approvedAt: Date
            let receipt: NativeDeliveryReceipt
        }

        struct PendingEthereumSettlement: Codable, Sendable {
            let settlement: EthereumNonceJournal.Settlement
            var protectedAtUptime: TimeInterval
        }

        enum PendingApproval: Codable, Sendable {
            case unowned
            case delivered(NativeDeliveryReceipt)
        }

        enum ClaimedApproval: Codable, Sendable {
            case ordinary(deadline: Date)
            case native(NativeApproval, context: NativeExecutionContext)

            var authority: ExtensionBridge.ExecutionAuthority {
                switch self {
                case .ordinary(let deadline): return .ordinary(deadline: deadline)
                case .native(let approval, let context):
                    return .native(approvedAt: approval.approvedAt, context: context)
                }
            }

            var deadline: Date { authority.executionDeadline }

            var broadcast: BroadcastApproval {
                switch self {
                case .ordinary:
                    return .ordinary
                case .native(let approval, _):
                    return .native(approval)
                }
            }
        }

        enum BroadcastApproval: Codable, Sendable {
            case ordinary
            case native(NativeApproval)
        }

        struct Claim: Sendable {
            let id: UUID
            let payload: ActiveRequestPayload
            let reviewedNonce: ReplacementNonce?
            var replacementNonce: ReplacementNonce?
        }

        struct Completion: Sendable {
            var since: Date
            let response: Data
            var acknowledged: Bool
            var pendingEthereumSettlement: PendingEthereumSettlement?
            var recoveredReceipt: EthereumNonceJournal.ReceiptRetention?
        }

        enum State: Sendable {
            case pending(request: ActiveRequestPayload, approval: PendingApproval, replacementNonce: ReplacementNonce?)
            case claimed(Claim, approval: ClaimedApproval)
            case broadcastPrepared(Claim, recoveryResponse: Data, approval: BroadcastApproval)
            case completed(Completion)

            var request: ActiveRequestPayload? {
                switch self {
                case .pending(let request, _, _): request
                case .claimed(let claim, _), .broadcastPrepared(let claim, _, _): claim.payload
                case .completed: nil
                }
            }

            var responseData: Data? {
                switch self {
                case .broadcastPrepared(_, let response, _): response
                case .completed(let completion): completion.response
                case .pending, .claimed: nil
                }
            }

            var isUncommitted: Bool {
                switch self {
                case .pending, .claimed: true
                case .broadcastPrepared, .completed: false
                }
            }

            var isActive: Bool {
                switch self {
                case .pending, .claimed, .broadcastPrepared:
                    return true
                case .completed:
                    return false
                }
            }
        }

        let id: Int
        let profileIdentifier: UUID?
        let enqueueAttempt: String
        let requestToken: UUID
        let responseOwnerDigest: Data
        let purpose: Purpose
        var host: String { NativeRequestContext.SiteIdentity.host(for: configurationKey) }
        let configurationKey: String
        let requestFingerprint: Data
        let authority: RequestAuthorityVersion
        let nonceIssuanceGeneration: UInt64?
        var authorizedAccount: WalletAccountDescriptor? { state.request?.authorizedAccount }
        var revisions: ProviderRevisions { authority.revisions }
        let admissionCreatedAt: Date
        let admissionContinuousTime: TimeInterval
        private(set) var approvalCutoff: Date
        private(set) var approvalLifetime: TimeInterval
        private(set) var createdAt: Date
        private(set) var state: State
        let nativeDeliveryNonce: NativeDeliveryNonce

        func remainingApprovalLifetime(at continuousTime: TimeInterval) -> TimeInterval {
            guard continuousTime.isFinite, continuousTime >= admissionContinuousTime else { return 0 }
            return max(0, approvalLifetime - (continuousTime - admissionContinuousTime))
        }

        mutating func shortenApproval(to cutoff: Date, now: Date, continuousTime: TimeInterval) -> Bool {
            let lifetime = cutoff <= now ? 0 : (continuousTime - admissionContinuousTime) + cutoff.timeIntervalSince(now)
            guard cutoff < approvalCutoff || lifetime < approvalLifetime else { return false }
            approvalCutoff = min(approvalCutoff, cutoff)
            approvalLifetime = min(approvalLifetime, lifetime)
            return true
        }

        func approvalDeadline(now: Date, continuousTime: TimeInterval) -> Date {
            min(approvalCutoff, now.addingTimeInterval(remainingApprovalLifetime(at: continuousTime)))
        }

        var replacementNonce: ReplacementNonce? {
            switch state {
            case .pending(_, _, let nonce): nonce
            case .claimed(let claim, _), .broadcastPrepared(let claim, _, _): claim.replacementNonce
            case .completed: nil
            }
        }

        var boundReplacementNonce: ReplacementNonce? {
            switch state {
            case .pending(_, _, let nonce): nonce
            case .claimed(let claim, _), .broadcastPrepared(let claim, _, _): claim.reviewedNonce
            case .completed: nil
            }
        }

        var hasReplacementNonce: Bool { replacementNonce != nil || boundReplacementNonce != nil }

        var pendingEthereumSettlement: PendingEthereumSettlement? {
            guard case .completed(let completion) = state else { return nil }
            return completion.pendingEthereumSettlement
        }

        var recoveredReceipt: EthereumNonceJournal.ReceiptRetention? {
            guard case .completed(let completion) = state else { return nil }
            return completion.recoveredReceipt
        }

        var nativeApproval: NativeApproval? {
            switch state {
            case .claimed(_, .native(let approval, _)),
                 .broadcastPrepared(_, _, .native(let approval)):
                return approval
            case .pending, .claimed, .broadcastPrepared, .completed:
                return nil
            }
        }

        var nativeDeliveryReceipt: NativeDeliveryReceipt? {
            if case .pending(_, .delivered(let receipt), _) = state {
                return receipt
            }
            return nativeApproval?.receipt
        }

        var nativeExecutionContext: NativeExecutionContext? {
            switch state {
            case .claimed(_, .native(_, let context)):
                return context
            case .pending, .claimed, .broadcastPrepared, .completed:
                return nil
            }
        }

        var claimedApproval: ClaimedApproval? {
            guard case .claimed(_, let approval) = state else { return nil }
            return approval
        }

        func authorizesExecution(
            authority: ExtensionBridge.ExecutionAuthority,
            now: Date,
            isCancelled: Bool
        ) -> Bool {
            guard claimedApproval?.authority == authority else { return false }
            return authority.allowsStoredExecution(at: now, isCancelled: isCancelled)
        }

        var responseAcknowledged: Bool {
            guard case .completed(let completion) = state else { return false }
            return completion.acknowledged
        }

        var handle: RequestHandle {
            RequestHandle(
                id: id,
                token: .init(value: requestToken),
                profileIdentifier: profileIdentifier
            )
        }

        mutating func claim(id: UUID, approval: ClaimedApproval, transactionReview: ExtensionBridge.TransactionNonceReview? = nil) -> Bool {
            guard case .pending(let request, let pendingApproval, let nonce) = state else { return false }
            switch (pendingApproval, approval) {
            case (.unowned, .ordinary):
                break
            case (.delivered(let receipt), .native(let native, _)) where receipt == native.receipt:
                break
            default:
                return false
            }
            var claim = Claim(id: id, payload: request, reviewedNonce: nonce, replacementNonce: nonce)
            if let transactionReview {
                guard case .ethereum(let body) = request.body, body.method == .signTransaction,
                      request.authorizedAccount == transactionReview.review.approvedAccount else { return false }
                var selection = ReplacementNonce(review: transactionReview.review)
                if selection != nil, selection != nonce {
                    guard let digest = transactionReview.catalogDigest, digest.count == SHA256.Digest.byteCount else { return false }
                    selection?.popupDraft = .init(claimID: id, catalogDigest: digest)
                }
                claim.replacementNonce = selection
            }
            state = .claimed(claim, approval: approval)
            return true
        }

        mutating func confirmReplacementNonce(_ nonce: ReplacementNonce?) -> Bool {
            guard case .claimed(var claim, let approval) = state, nonceIssuanceGeneration != nil else { return false }
            claim.replacementNonce = nonce
            state = .claimed(claim, approval: approval)
            return true
        }

        mutating func returnToReview(replacementNonce: ReplacementNonce?) -> Bool {
            guard case .claimed(let claim, let approval) = state else { return false }
            let pending: PendingApproval
            switch approval {
            case .ordinary: pending = .unowned
            case .native(let approved, _): pending = .delivered(approved.receipt)
            }
            state = .pending(request: claim.payload, approval: pending, replacementNonce: replacementNonce)
            return true
        }

        mutating func prepareBroadcast(recoveryResponse: Data) -> Bool {
            guard case .claimed(let claim, let approval) = state else { return false }
            state = .broadcastPrepared(claim, recoveryResponse: recoveryResponse, approval: approval.broadcast)
            return true
        }

        mutating func recoverBroadcast(claimID: UUID, recoveryResponse: Data) -> Bool {
            guard nonceIssuanceGeneration != nil else { return false }
            switch state {
            case .pending(let request, _, let nonce):
                let claim = Claim(id: claimID, payload: request, reviewedNonce: nil, replacementNonce: nonce)
                state = .broadcastPrepared(claim, recoveryResponse: recoveryResponse, approval: .ordinary)
            case .claimed(let previous, let approval):
                let claim = Claim(id: claimID, payload: previous.payload, reviewedNonce: previous.reviewedNonce,
                                  replacementNonce: previous.replacementNonce)
                state = .broadcastPrepared(claim, recoveryResponse: recoveryResponse, approval: approval.broadcast)
            case .broadcastPrepared(let claim, let existing, _):
                return claim.id == claimID && existing == recoveryResponse
            case .completed: return false
            }
            return true
        }

        enum DeliveryChange: Sendable {
            case changed, unchanged, ownershipLost
        }

        mutating func recordDeliveryReceipt(_ receipt: NativeDeliveryReceipt) -> DeliveryChange {
            guard case .pending(let request, _, let nonce) = state,
                  receipt.nativeDeliveryNonce == nativeDeliveryNonce else { return .ownershipLost }
            if let existing = nativeDeliveryReceipt {
                return existing == receipt ? .unchanged : .ownershipLost
            }
            state = .pending(request: request, approval: .delivered(receipt), replacementNonce: nonce)
            return .changed
        }

        mutating func clearDeliveryReceipt(
            nonce: NativeDeliveryNonce,
            runtimeInstanceIdentifier: UUID
        ) -> DeliveryChange {
            guard case .pending(let request, _, let replacement) = state,
                  nativeDeliveryNonce == nonce else { return .ownershipLost }
            guard let existing = nativeDeliveryReceipt else { return .unchanged }
            guard existing.matches(nativeDeliveryNonce: nonce, runtimeInstanceIdentifier: runtimeInstanceIdentifier) else {
                return .ownershipLost
            }
            state = .pending(request: request, approval: .unowned, replacementNonce: replacement)
            return .changed
        }

        enum Acknowledgment: Sendable {
            case recorded, alreadyRecorded, notCompleted
        }

        func storedResponseExpired(at now: ClockSample) -> Bool {
            guard case .completed(let completion) = state, completion.pendingEthereumSettlement == nil,
                  completion.recoveredReceipt == nil else { return false }
            return now.wall.timeIntervalSince(completion.since) >= ExtensionBridge.responseExpiry &&
                now.passedWallRetryWindow(admittedAt: admissionCreatedAt)
        }

        mutating func acknowledgeResponse() -> Acknowledgment {
            guard case .completed(var completion) = state else { return .notCompleted }
            guard !completion.acknowledged else { return .alreadyRecorded }
            completion.acknowledged = true
            state = .completed(completion)
            return .recorded
        }

        mutating func complete(response: Data, at date: Date, retention: EthereumNonceJournal.ReceiptRetention? = nil) {
            state = .completed(Completion(since: max(createdAt, date), response: response,
                                          acknowledged: false, recoveredReceipt: retention))
        }

        mutating func updatePendingSettlement(_ settlement: PendingEthereumSettlement?) -> Bool {
            guard case .completed(var completion) = state, nonceIssuanceGeneration != nil else { return false }
            completion.pendingEthereumSettlement = settlement
            state = .completed(completion)
            return true
        }

        mutating func updateReceiptRetention(_ retention: EthereumNonceJournal.ReceiptRetention) -> Bool {
            guard case .completed(var completion) = state, completion.recoveredReceipt != nil else { return false }
            completion.recoveredReceipt = retention
            state = .completed(completion)
            return true
        }

        mutating func normalizeFutureDates(now: Date, futureLimit: Date) -> Bool {
            var changed = false
            if createdAt > (state.isUncommitted ? now : futureLimit) {
                createdAt = now
                if state.isUncommitted {
                    let lifetime = min(approvalLifetime, ExtensionBridge.requestTTL)
                    approvalCutoff = min(approvalCutoff, now.addingTimeInterval(lifetime))
                }
                changed = true
            }
            if case .completed(var completion) = state, completion.since > futureLimit {
                completion.since = max(createdAt, now)
                state = .completed(completion)
                changed = true
            }
            return changed
        }
    }
}

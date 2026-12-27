import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation
import CryptoKit

struct ExtensionRequestProfile: Sendable {
    var state: State
    var deferredEthereumRequests = Set<RequestHandle>()
    var ethereumRequestsWithoutEvidence = Set<RequestHandle>()
    private(set) var expiredResponses = Set<RequestHandle>()

    func shouldListCompletion(_ record: Record) -> Bool {
        !record.state.isActive && !record.responseAcknowledged &&
            !deferredEthereumRequests.contains(record.handle) && !expiredResponses.contains(record.handle)
    }

    func isOutstandingManualSwitch(_ record: Record) -> Bool {
        record.purpose == .manualSwitch && (record.state.isActive || shouldListCompletion(record))
    }

    func request(for record: Record) -> SafariRequest? {
        guard let payload = record.state.request else { return nil }
        var request = payload.request(for: record)
        if request.usesAccountSelectionContext || request.provider == .ethereum {
            let authority = Self.authoritySnapshot(state, configurationKey: record.configurationKey)
            if Self.authorityMatches(record.authority, current: authority.version, provider: request.provider) {
                if request.usesAccountSelectionContext {
                    request.accountSelectionContext = .init(authority: authority)
                }
                if request.provider == .ethereum {
                    request.authorizedEthereumChainId = authority.ethereumChainId
                }
            }
        }
        return request
    }

    mutating func complete(at index: Int, response: Data, date: Date, retention: ExtensionRequestStoreFiles.ReceiptRetention? = nil) {
        state.records[index].complete(response: response, at: date)
        state.records[index].recoveredReceipt = retention
    }

    struct ActiveRequestPayload: Codable, Sendable {
        let name: String
        let provider: InpageProvider
        let admissionDeadlineMilliseconds: Int
        let authorizedAccount: WalletAccountDescriptor?
        let bodyData: Data
        let body: SafariRequest.Body

        private enum CodingKeys: String, CodingKey, Sendable {
            case name, provider, admissionDeadlineMilliseconds, authorizedAccount, bodyData
        }

        init?(request: SafariRequest, body: [String: Any]) {
            guard let bodyData = ExtensionBridge.payloadData(body, options: [.sortedKeys]) else { return nil }
            name = request.name
            provider = request.provider
            admissionDeadlineMilliseconds = request.admissionDeadlineMilliseconds
            authorizedAccount = request.authorizedAccount
            self.bodyData = bodyData
            self.body = request.body
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            provider = try values.decode(InpageProvider.self, forKey: .provider)
            admissionDeadlineMilliseconds = try values.decode(Int.self, forKey: .admissionDeadlineMilliseconds)
            authorizedAccount = try values.decodeIfPresent(WalletAccountDescriptor.self, forKey: .authorizedAccount)
            bodyData = try values.decode(Data.self, forKey: .bodyData)
            guard admissionDeadlineMilliseconds > 0,
                  admissionDeadlineMilliseconds <= 9_007_199_254_740_991,
                  bodyData.count <= ExtensionBridge.maximumPayloadBytes,
                  let object = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                  let body = SafariRequest.Body(provider: provider, name: name, json: object) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid active request payload"))
            }
            self.body = body
        }

        func request(for record: Record) -> SafariRequest {
            SafariRequest(
                id: record.id,
                name: name,
                provider: provider,
                body: body,
                host: record.host,
                configurationKey: record.configurationKey,
                enqueueAttempt: record.enqueueAttempt,
                admissionDeadlineMilliseconds: admissionDeadlineMilliseconds,
                authority: record.authority,
                authorizedAccount: authorizedAccount
            )
        }

        func wireObject(for record: Record) -> [String: Any]? {
            guard let body = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else { return nil }
            let object: [String: Any] = [
                "id": record.id,
                "name": name,
                "provider": provider.rawValue,
                "body": body,
                "host": record.host,
                "configurationKey": record.configurationKey,
                "enqueueAttempt": record.enqueueAttempt,
                "admissionDeadline": admissionDeadlineMilliseconds,
                "authority": record.authority.json,
                "workflowVersion": ExtensionBridge.workflowVersion,
            ]
            return object
        }
    }

    struct State: Codable, Sendable {
        let schemaVersion: Int
        let workflowVersion: Int
        let profileIdentifier: UUID?
        let authorityEpoch: UUID
        var revocationCursor: WalletAuthorityRevocationLedger.Cursor
        var customNetworkReset: UUID?
        var authoritySequence: Int
        var reclaimedAuthorityRevision: Int
        var origins: [String: OriginState]
        var mutationReceipts: [MutationReceipt]
        var notifications: ConfigurationOutbox
        var records: [Record]
        var releasedAttempts: [ReleasedAttempt]
        var unreadableOriginKeys: [String]?

        func authorityContext(_ configurationKey: String) -> String {
            let identity = authorityEpoch.uuidString.lowercased() + "\n" + configurationKey
            return WalletEncoding.hexString(Data(SHA256.hash(data: Data(identity.utf8))))
        }

        func permissionKey(_ configurationKey: String, boundContext: String? = nil) -> String {
            configurationKey.hasPrefix("file:") ? "local:" + (boundContext ?? authorityContext(configurationKey)) : configurationKey
        }

        var referencedPermissions: Set<String> {
            Set(records.map { permissionKey($0.configurationKey) } + mutationReceipts.map(\.configurationKey))
        }

        private struct OriginKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        private enum CodingKeys: String, CodingKey, Sendable {
            case schemaVersion, workflowVersion, profileIdentifier, authorityEpoch, revocationCursor, customNetworkReset
            case authoritySequence, reclaimedAuthorityRevision, origins, mutationReceipts, notifications, records, releasedAttempts
        }

        init(
            profileIdentifier: UUID?,
            authorityEpoch: UUID,
            revocationCursor: WalletAuthorityRevocationLedger.Cursor
        ) {
            schemaVersion = ExtensionRequestProfile.profileSchemaVersion
            workflowVersion = ExtensionBridge.workflowVersion
            self.profileIdentifier = profileIdentifier
            self.authorityEpoch = authorityEpoch
            self.revocationCursor = revocationCursor
            authoritySequence = 0
            reclaimedAuthorityRevision = 0
            origins = [:]
            mutationReceipts = []
            notifications = ConfigurationOutbox()
            records = []
            releasedAttempts = []
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
            workflowVersion = try values.decode(Int.self, forKey: .workflowVersion)
            profileIdentifier = try values.decodeIfPresent(UUID.self, forKey: .profileIdentifier)
            authorityEpoch = try values.decode(UUID.self, forKey: .authorityEpoch)
            revocationCursor = try values.decode(WalletAuthorityRevocationLedger.Cursor.self, forKey: .revocationCursor)
            customNetworkReset = try values.decodeIfPresent(UUID.self, forKey: .customNetworkReset)
            authoritySequence = try values.decode(Int.self, forKey: .authoritySequence)
            reclaimedAuthorityRevision = try values.decode(Int.self, forKey: .reclaimedAuthorityRevision)
            mutationReceipts = try values.decode([MutationReceipt].self, forKey: .mutationReceipts)
            notifications = try values.decode(ConfigurationOutbox.self, forKey: .notifications)
            records = try values.decode([Record].self, forKey: .records)
            releasedAttempts = try values.decode([ReleasedAttempt].self, forKey: .releasedAttempts)
            if let decodedOrigins = try? values.decode([String: OriginState].self, forKey: .origins) {
                origins = decodedOrigins
            } else {
                origins = [:]
                let container = try? values.nestedContainer(keyedBy: OriginKey.self, forKey: .origins)
                unreadableOriginKeys = container?.allKeys.prefix(maximumOrigins).map(\.stringValue) ?? []
            }
        }
    }

    struct OriginState: Codable, Sendable {
        var ethereumAccount: WalletAccountDescriptor?
        var ethereumChainId = "0x1"
        var solanaAccount: WalletAccountDescriptor?
        var revisions: ProviderRevisions
    }

    struct ConfigurationOutbox: Codable, Sendable {
        private struct Entry: Codable, Sendable {
            let configurationKey: String
            let token: UUID
            let createdAt: Date
            var attemptedCycles: [String] = []

            var hasValidAttempts: Bool {
                attemptedCycles.count < ConfigurationOutbox.maximumAttempts &&
                    Set(attemptedCycles).count == attemptedCycles.count &&
                    attemptedCycles.allSatisfy { WireProtocol.validate(.privateToken, value: $0) }
            }
        }

        private static let maximumAttempts = 3
        private static let maximumKeyBytes = 1_024 * 1_024
        static let maximumEncodedBytes = 2 * maximumKeyBytes + maximumOrigins * 256
        private var entries: [Entry] = []
        private enum CodingKeys: String, CodingKey { case entries }

        init() {}

        init(from decoder: Decoder) {
            // Advisory hints must not make valid permissions or requests unreadable.
            guard let values = try? decoder.container(keyedBy: CodingKeys.self),
                  var rows = try? values.nestedUnkeyedContainer(forKey: .entries) else { return }
            var seenKeys = Set<String>()
            var seenTokens = Set<UUID>()
            var bytes = 0
            while !rows.isAtEnd && rows.currentIndex < maximumOrigins {
                guard let row = try? rows.superDecoder() else { break }
                guard let entry = try? Entry(from: row),
                      entry.hasValidAttempts, entry.createdAt.timeIntervalSince1970.isFinite,
                      Self.validNotificationKey(entry.configurationKey),
                      bytes + entry.configurationKey.utf8.count <= Self.maximumKeyBytes,
                      !seenKeys.contains(entry.configurationKey), !seenTokens.contains(entry.token) else { continue }
                entries.append(entry)
                bytes += entry.configurationKey.utf8.count
                seenKeys.insert(entry.configurationKey)
                seenTokens.insert(entry.token)
            }
        }

        var isEmpty: Bool { entries.isEmpty }

        private static func validNotificationKey(_ key: String) -> Bool {
            if key == "local-files" { return true }
            guard let url = ExtensionRequestProfile.validatedConfigurationURL(key), url.scheme != "file" else { return false }
            switch url.scheme {
            case "http": return url.port != 80
            case "https": return url.port != 443
            default: return true
            }
        }

        mutating func enqueue(_ permissionKey: String, at now: Date) {
            let configurationKey = ExtensionRequestProfile.isFilePermission(permissionKey) ? "local-files" : permissionKey
            guard Self.validNotificationKey(configurationKey) else { return }
            entries.removeAll { $0.configurationKey == configurationKey }
            var bytes = entries.reduce(configurationKey.utf8.count) { $0 + $1.configurationKey.utf8.count }
            while entries.count >= maximumOrigins || bytes > Self.maximumKeyBytes {
                guard let victim = entries.indices.min(by: { left, right in
                    let a = entries[left], b = entries[right]
                    if a.attemptedCycles.isEmpty != b.attemptedCycles.isEmpty { return !a.attemptedCycles.isEmpty }
                    return a.createdAt < b.createdAt
                }) else { return }
                bytes -= entries.remove(at: victim).configurationKey.utf8.count
            }
            entries.append(Entry(configurationKey: configurationKey, token: UUID(), createdAt: now))
        }

        mutating func expire(at now: Date) -> Bool {
            let count = entries.count
            entries.removeAll { now.timeIntervalSince($0.createdAt) >= ExtensionBridge.responseExpiry }
            return count != entries.count
        }

        mutating func take(includeRetries: Bool, cycleToken: String) -> [ConfigurationNotification] {
            let batch = Array(entries.lazy.filter {
                $0.attemptedCycles.isEmpty || (includeRetries && !$0.attemptedCycles.contains(cycleToken))
            }.prefix(ExtensionBridge.maximumRetainedRequests))
            guard !batch.isEmpty else { return [] }
            let selected = Set(batch.map(\.token))
            entries.removeAll { selected.contains($0.token) }
            for var entry in batch where entry.attemptedCycles.count + 1 < Self.maximumAttempts {
                entry.attemptedCycles.append(cycleToken)
                entries.append(entry)
            }
            return batch.map { ConfigurationNotification(configurationKey: $0.configurationKey, token: $0.token) }
        }

        mutating func acknowledge(_ tokens: Set<UUID>) -> Bool {
            let count = entries.count
            entries.removeAll { tokens.contains($0.token) }
            return count != entries.count
        }
    }

    struct MutationReceipt: Codable, Sendable {
        let configurationKey: String
        let provider: InpageProvider
        let attempt: String
        let expected: RequestAuthorityVersion
        let createdAt: Date
    }

    struct ReleasedAttempt: Codable, Sendable {
        static let storageCharge = 512

        let id: Int
        let requestToken: UUID
        let enqueueAttempt: String
        let admissionCreatedAt: Date
        let admissionContinuousTime: TimeInterval
        let originContext: String
        let ownerDigest: Data

        var isValid: Bool {
            WireProtocol.validate(.requestID, value: id) &&
                ExtensionBridge.isValidEnqueueAttempt(enqueueAttempt) &&
                admissionCreatedAt.timeIntervalSince1970.isFinite &&
                admissionContinuousTime.isFinite && admissionContinuousTime >= 0 &&
                WireProtocol.validate(.authorityContext, value: originContext) &&
                ownerDigest.count == SHA256.Digest.byteCount
        }

        func expired(at now: ClockSample) -> Bool {
            now.passedRetryWindow(admittedAt: admissionCreatedAt, continuousTime: admissionContinuousTime)
        }
    }

    struct Record: Codable, Sendable {
        enum Purpose: String, Codable, Sendable {
            case ordinary, manualSwitch, broadcast, networkAddition

            init(provider: InpageProvider, name: String) {
                switch (provider, name) {
                case (.unknown, "switchAccount"), (.multiple, "switchAccount"): self = .manualSwitch
                case (.ethereum, "signTransaction"), (.solana, "signAndSendTransaction"): self = .broadcast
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
            let settlement: ExtensionRequestStoreFiles.EthereumBroadcastSettlement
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

        enum State: Codable, Sendable {
            case pending(request: ActiveRequestPayload, approval: PendingApproval)
            case claimed(claimID: UUID, request: ActiveRequestPayload, approval: ClaimedApproval)
            case broadcastPrepared(
                claimID: UUID,
                request: ActiveRequestPayload,
                recoveryResponse: Data,
                approval: BroadcastApproval
            )
            case completed(since: Date, response: Data, acknowledged: Bool)

            var request: ActiveRequestPayload? {
                switch self {
                case .pending(let request, _), .claimed(_, let request, _),
                     .broadcastPrepared(_, let request, _, _):
                    return request
                case .completed:
                    return nil
                }
            }

            var responseData: Data? {
                switch self {
                case .broadcastPrepared(_, _, let response, _),
                     .completed(_, let response, _):
                    return response
                case .pending, .claimed:
                    return nil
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
        var approvalCutoff: Date
        var approvalLifetime: TimeInterval
        var createdAt: Date
        var state: State
        var replacementNonce: ReplacementNonce?
        var claimedReviewNonce: ReplacementNonce?
        var pendingEthereumSettlement: PendingEthereumSettlement?
        var recoveredReceipt: ExtensionRequestStoreFiles.ReceiptRetention?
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

        var boundReplacementNonce: ReplacementNonce? {
            switch state {
            case .claimed, .broadcastPrepared: claimedReviewNonce
            case .pending, .completed: replacementNonce
            }
        }

        var nativeApproval: NativeApproval? {
            switch state {
            case .claimed(_, _, .native(let approval, _)),
                 .broadcastPrepared(_, _, _, .native(let approval)):
                return approval
            case .pending, .claimed, .broadcastPrepared, .completed:
                return nil
            }
        }

        var nativeDeliveryReceipt: NativeDeliveryReceipt? {
            if case .pending(_, .delivered(let receipt)) = state {
                return receipt
            }
            return nativeApproval?.receipt
        }

        var nativeExecutionContext: NativeExecutionContext? {
            switch state {
            case .claimed(_, _, .native(_, let context)):
                return context
            case .pending, .claimed, .broadcastPrepared, .completed:
                return nil
            }
        }

        var claimedApproval: ClaimedApproval? {
            guard case .claimed(_, _, let approval) = state else { return nil }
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
            guard case .completed(_, _, let acknowledged) = state else {
                return false
            }
            return acknowledged
        }

        var handle: RequestHandle {
            RequestHandle(
                id: id,
                token: .init(value: requestToken),
                profileIdentifier: profileIdentifier
            )
        }

        mutating func claim(id: UUID, approval: ClaimedApproval, transactionReview: ExtensionBridge.TransactionNonceReview? = nil) -> Bool {
            guard case .pending(let request, let pendingApproval) = state else { return false }
            switch (pendingApproval, approval) {
            case (.unowned, .ordinary):
                break
            case (.delivered(let receipt), .native(let native, _)) where receipt == native.receipt:
                break
            default:
                return false
            }
            if let transactionReview {
                guard case .ethereum(let body) = request.body, body.method == .signTransaction,
                      authorizedAccount == transactionReview.execution.approvedAccount else { return false }
            }
            claimedReviewNonce = replacementNonce
            if let transactionReview {
                var selection = ReplacementNonce(execution: transactionReview.execution)
                if selection != nil, selection != replacementNonce {
                    guard let digest = transactionReview.catalogDigest, digest.count == SHA256.Digest.byteCount else { return false }
                    selection?.popupDraft = .init(claimID: id, catalogDigest: digest)
                }
                replacementNonce = selection
            }
            state = .claimed(claimID: id, request: request, approval: approval)
            return true
        }

        mutating func prepareBroadcast(recoveryResponse: Data) -> Bool {
            guard case .claimed(let claimID, let request, let approval) = state else { return false }
            state = .broadcastPrepared(
                claimID: claimID, request: request,
                recoveryResponse: recoveryResponse, approval: approval.broadcast
            )
            return true
        }

        enum DeliveryChange: Sendable {
            case changed, unchanged, ownershipLost
        }

        mutating func recordDeliveryReceipt(_ receipt: NativeDeliveryReceipt) -> DeliveryChange {
            guard case .pending(let request, _) = state,
                  receipt.nativeDeliveryNonce == nativeDeliveryNonce else { return .ownershipLost }
            if let existing = nativeDeliveryReceipt {
                return existing == receipt ? .unchanged : .ownershipLost
            }
            state = .pending(request: request, approval: .delivered(receipt))
            return .changed
        }

        mutating func clearDeliveryReceipt(
            nonce: NativeDeliveryNonce,
            runtimeInstanceIdentifier: UUID
        ) -> DeliveryChange {
            guard case .pending(let request, _) = state,
                  nativeDeliveryNonce == nonce else { return .ownershipLost }
            guard let existing = nativeDeliveryReceipt else { return .unchanged }
            guard existing.matches(nativeDeliveryNonce: nonce, runtimeInstanceIdentifier: runtimeInstanceIdentifier) else {
                return .ownershipLost
            }
            state = .pending(request: request, approval: .unowned)
            return .changed
        }

        enum Acknowledgment: Sendable {
            case recorded, alreadyRecorded, notCompleted
        }

        func storedResponseExpired(at now: ClockSample) -> Bool {
            guard pendingEthereumSettlement == nil, recoveredReceipt == nil,
                  case .completed(let since, _, _) = state else { return false }
            return now.wall.timeIntervalSince(since) >= ExtensionBridge.responseExpiry &&
                now.passedWallRetryWindow(admittedAt: admissionCreatedAt)
        }

        mutating func acknowledgeResponse() -> Acknowledgment {
            guard case .completed(let since, let response, let acknowledged) = state else { return .notCompleted }
            guard !acknowledged else { return .alreadyRecorded }
            state = .completed(since: since, response: response, acknowledged: true)
            return .recorded
        }

        @discardableResult
        mutating func restorePendingClaim() -> Bool {
            guard case .claimed(_, let request, .ordinary) = state else {
                return false
            }
            claimedReviewNonce = nil
            state = .pending(request: request, approval: .unowned)
            return true
        }

        mutating func returnToReview() -> Bool {
            guard case .claimed(_, let request, let approval) = state else { return false }
            claimedReviewNonce = nil
            switch approval {
            case .ordinary:
                state = .pending(request: request, approval: .unowned)
            case .native(let approved, _):
                state = .pending(request: request, approval: .delivered(approved.receipt))
            }
            return true
        }

        mutating func complete(response: Data, at date: Date) {
            replacementNonce = nil
            claimedReviewNonce = nil
            pendingEthereumSettlement = nil
            recoveredReceipt = nil
            state = .completed(
                since: max(createdAt, date),
                response: response,
                acknowledged: false
            )
        }
    }

    enum PendingDeadlineTransition: Sendable {
        case active(SafariRequest, deadline: Date), expired, unavailable
    }

    enum AuthorityStatus: Sendable { case current, stale, inconsistentGrant }

    static let profileSchemaVersion = 10
    static let maximumProfileBytes =
        ExtensionBridge.maximumRetainedBytes + maximumAuthorityBytes + maximumMutationReceiptBytes +
            ConfigurationOutbox.maximumEncodedBytes + 64 * 1024
    static let maximumOrigins = WireProtocol.maximumOrigins
    static let maximumAuthorityBytes = 1_024 * 1_024
    static let maximumMutationReceipts = 256
    static let maximumMutationReceiptBytes = 256 * 1_024
    static let mutationReceiptLifetime: TimeInterval = 60 * 60
    static let maximumRevision = 9_007_199_254_740_991
    static let futureSkew = ExtensionBridge.admissionDeadlineFutureSkew

    struct ReceiptIdentity: Sendable {
        let nativeDeliveryNonce: NativeDeliveryNonce
        let runtimeInstanceIdentifier: UUID
    }

    private static func removalInvalidates(_ request: ActiveRequestPayload, matching removal: WalletAuthorityRevocationLedger.Removals) -> Bool {
        switch request.body {
        case .ethereum(let body):
            switch body.method {
            case .requestAccounts:
                return request.authorizedAccount.map(removal.matches) ?? true
            case .signPersonalMessage, .signTypedMessage, .signTransaction:
                return request.authorizedAccount.map(removal.matches) == true
            case .addEthereumChain, .switchEthereumChain, .ecRecover:
                return false
            }
        case .solana(let body):
            if body.method == .connect {
                return request.authorizedAccount.map(removal.matches) ?? true
            }
            return request.authorizedAccount.map(removal.matches) == true
        case .unknown:
            return true
        }
    }

    static func isFilePermission(_ key: String) -> Bool {
        key.hasPrefix("local:") && WireProtocol.validate(.authorityContext, value: String(key.dropFirst(6)))
    }

    static func validPermissionKey(_ value: String) -> Bool {
        isFilePermission(value) || (!value.hasPrefix("file:") && validConfigurationKey(value))
    }

    static func validConfigurationKey(_ value: String) -> Bool {
        validatedConfigurationURL(value) != nil
    }

    private static func validatedConfigurationURL(_ value: String) -> URL? {
        guard value.utf8.count <= 4_096 else { return nil }
        return NativeRequestContext.SiteIdentity.validatedURL(for: value)
    }

    static func revisions(ethereum: Int, solana: Int) -> ProviderRevisions {
        ProviderRevisions(rawValue: ["ethereum": ethereum, "solana": solana])!
    }

    static func ethereumNonceStamp(_ epoch: UUID?, context: String) -> String? {
        guard let epoch else { return nil }
        let seed = Data((context + "\n" + epoch.uuidString.lowercased()).utf8)
        return WalletEncoding.hexString(Data(SHA256.hash(data: seed)))
    }

    static func authoritySnapshot(_ profile: State, configurationKey: String, ethereumNonceEpoch: UUID? = nil) -> RequestAuthoritySnapshot {
        let context = profile.authorityContext(configurationKey)
        let key = profile.permissionKey(configurationKey, boundContext: context)
        let origin = profile.origins[key]
        return .init(
            version: .init(context: context, revisions: origin?.revisions ?? revisions(
                ethereum: profile.reclaimedAuthorityRevision, solana: profile.reclaimedAuthorityRevision
            ), ethereumNonceEpoch: ethereumNonceStamp(ethereumNonceEpoch, context: context)),
            ethereumAccount: origin?.ethereumAccount,
            ethereumChainId: origin?.ethereumChainId ?? "0x1",
            solanaAccount: origin?.solanaAccount
        )
    }

    static func authorityMatches(
        _ expected: RequestAuthorityVersion,
        current: RequestAuthorityVersion,
        provider: InpageProvider,
        requestName: String? = nil
    ) -> Bool {
        guard expected.context == current.context else { return false }
        if provider == .ethereum && requestName == SafariRequest.Ethereum.Method.ecRecover.rawValue {
            return true
        }
        switch provider {
        case .ethereum: return expected.revisions.ethereum == current.revisions.ethereum
        case .solana: return expected.revisions.solana == current.revisions.solana
        case .unknown, .multiple: return expected.revisions == current.revisions
        }
    }

    static func authorityIsCurrent(_ record: Record, in profile: State) -> Bool {
        authorityStatus(record, in: profile) == .current
    }

    static func authorityStatus(_ record: Record, in profile: State) -> AuthorityStatus {
        guard let request = record.state.request else { return .stale }
        let provider = request.provider
        let name = request.name
        let snapshot = authoritySnapshot(profile, configurationKey: record.configurationKey)
        guard authorityMatches(record.authority, current: snapshot.version,
                               provider: provider, requestName: name) else { return .stale }
        let account: WalletAccountDescriptor?
        let requiresGrant: Bool
        switch provider {
        case .ethereum:
            guard let method = SafariRequest.Ethereum.Method(rawValue: name) else { return .stale }
            switch method {
            case .ecRecover: return .current
            case .requestAccounts, .addEthereumChain, .switchEthereumChain: requiresGrant = false
            default: requiresGrant = true
            }
            account = snapshot.ethereumAccount
        case .solana:
            requiresGrant = name != SafariRequest.Solana.Method.connect.rawValue
            account = snapshot.solanaAccount
        case .unknown, .multiple:
            return .current
        }
        return (!requiresGrant || account != nil) && record.authorizedAccount == account
            ? .current : .inconsistentGrant
    }

    static func nextRevision(in profile: inout State) -> Int? {
        guard profile.authoritySequence < Self.maximumRevision else { return nil }
        profile.authoritySequence += 1
        return profile.authoritySequence
    }

    @discardableResult
    static func expireMutationReceipts(in profile: inout State, now: Date) -> Bool {
        let previousCount = profile.mutationReceipts.count
        profile.mutationReceipts.removeAll { now.timeIntervalSince($0.createdAt) >= Self.mutationReceiptLifetime }
        return previousCount != profile.mutationReceipts.count
    }

    static func pinOrigin(in profile: inout State, configurationKey: String, now: Date) -> Bool {
        let configurationKey = profile.permissionKey(configurationKey)
        if profile.origins[configurationKey] != nil { return true }
        profile.origins[configurationKey] = .init(revisions: revisions(
            ethereum: profile.reclaimedAuthorityRevision, solana: profile.reclaimedAuthorityRevision
        ))
        return makeRoomForAuthority(in: &profile, excluding: configurationKey, now: now)
    }

    @discardableResult
    private mutating func pruneDefaultOrigins() -> Bool {
        let fallback = state.reclaimedAuthorityRevision
        let candidates = state.origins.compactMap { key, origin -> String? in
            guard origin.ethereumAccount == nil, origin.solanaAccount == nil,
                  origin.ethereumChainId == "0x1",
                  origin.revisions.ethereum == fallback, origin.revisions.solana == fallback else { return nil }
            return key
        }
        guard !candidates.isEmpty else { return false }
        let pinned = state.referencedPermissions
        let count = state.origins.count
        for key in candidates where !pinned.contains(key) {
            state.origins.removeValue(forKey: key)
        }
        return state.origins.count != count
    }

    static func makeRoomForAuthority(in profile: inout State, excluding configurationKey: String? = nil, now: Date) -> Bool {
        if authorityFits(profile.origins) { return true }
        let referenced = profile.referencedPermissions
        let removable = profile.origins.filter { key, origin in
            key != configurationKey && !referenced.contains(key) &&
                origin.ethereumAccount == nil && origin.solanaAccount == nil
        }.map(\.key).sorted()
        guard !removable.isEmpty, let revision = nextRevision(in: &profile) else { return false }
        profile.reclaimedAuthorityRevision = revision
        for key in removable {
            if let removed = profile.origins.removeValue(forKey: key), removed.ethereumChainId != "0x1" {
                profile.notifications.enqueue(key, at: now)
            }
            if authorityFits(profile.origins) { return true }
        }
        return false
    }

    static func authorityFits(_ origins: [String: OriginState]) -> Bool {
        origins.count <= Self.maximumOrigins &&
            (try? ExtensionRequestProfileCodec.encode(origins).count).map { $0 <= Self.maximumAuthorityBytes } == true
    }

    static func requestIsAuthorized(_ request: SafariRequest, by snapshot: RequestAuthoritySnapshot) -> Bool {
        switch request.body {
        case .ethereum(let body):
            switch body.method {
            case .requestAccounts, .addEthereumChain, .switchEthereumChain, .ecRecover:
                return true
            case .signPersonalMessage, .signTypedMessage, .signTransaction:
                guard let account = snapshot.ethereumAccount,
                      account.coin.normalizedAddress(body.address) == account.normalizedAddress else { return false }
                if let chain = body.currentChainId, String.hex(chain, withPrefix: true) != snapshot.ethereumChainId { return false }
                return body.method != .signTransaction || body.currentChainId != nil
            }
        case .solana(let body):
            return body.method == .connect || snapshot.solanaAccount?.normalizedAddress == body.publicKey
        case .unknown:
            return true
        }
    }

    mutating func invalidateStaleRequests(
        configurationKey: String,
        excluding: RequestHandle?,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool {
        invalidateStaleRequests(permissions: [state.permissionKey(configurationKey)], excluding: excluding, now: now, responses: responses)
    }

    private mutating func invalidateStaleRequests(
        permissions: Set<String>,
        excluding: RequestHandle? = nil,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool {
        guard !permissions.isEmpty else { return true }
        for index in state.records.indices {
            let record = state.records[index]
            guard record.state.isUncommitted, record.handle != excluding,
                  !deferredEthereumRequests.contains(record.handle),
                  permissions.contains(state.permissionKey(record.configurationKey, boundContext: record.authority.context)),
                  !Self.authorityIsCurrent(record, in: state) else { continue }
            guard rejectStaleRequest(at: index, now: now, responses: responses) else { return false }
        }
        return true
    }

    private mutating func rejectStaleRequest(at index: Int, now: Date, responses: ExtensionResponseEncoder) -> Bool {
        guard let request = request(for: state.records[index]),
              let response = responses.boundedResponseData(ResponseToExtension(
                for: request, payload: .error(.init(messageKey: .providerNotReady, code: 4100))
              ), request: request) else { return false }
        complete(at: index, response: response, date: now)
        return true
    }

    private mutating func invalidateCustomNetworkRequests(
        catalogOwnedChainIds: Set<Int>, now: Date, responses: ExtensionResponseEncoder
    ) -> Bool {
        for index in state.records.indices {
            let record = state.records[index]
            guard record.state.isUncommitted, let payload = record.state.request,
                  case .ethereum(let body) = payload.body,
                  body.method == .switchEthereumChain || body.method == .addEthereumChain,
                  let target = body.switchToChainId, target > 0, !catalogOwnedChainIds.contains(target) else { continue }
            guard rejectStaleRequest(at: index, now: now, responses: responses) else { return false }
        }
        return true
    }

    mutating func applyAuthorityEffect(
        _ response: ResponseToExtension,
        record: Record,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool {
        guard let mutation = response.mutation else { return response.approvedAccounts.isEmpty }
        let permission = state.permissionKey(record.configurationKey, boundContext: record.authority.context)
        guard var origin = self.state.origins[permission] else { return false }
        switch mutation {
        case .accounts(let updates):
            guard let request = self.request(for: record) else { return false }
            switch request.body {
            case .ethereum(let body):
                guard body.method == .requestAccounts, updates.count == 1,
                      updates.first?.provider == .ethereum else { return false }
            case .solana(let body):
                guard body.method == .connect, updates.count == 1,
                      updates.first?.provider == .solana else { return false }
            case .unknown:
                break
            }
            guard Set(updates.map(\.provider)).count == updates.count,
                  response.approvedAccounts.allSatisfy(\.isValid),
                  Set(response.approvedAccounts.map(\.coin)).count == response.approvedAccounts.count else { return false }
            var matched = Set<WalletAccountDescriptor>()
            for update in updates {
                switch update {
                case .ethereum(let address, let chainId):
                    guard let account = response.approvedAccounts.first(where: {
                        $0.coin == .ethereum && $0.normalizedAddress == WalletCoin.ethereum.normalizedAddress(address)
                    }), Self.canonicalChainID(chainId) else { return false }
                    matched.insert(account)
                    if origin.ethereumAccount == account && origin.ethereumChainId == chainId { continue }
                    origin.ethereumAccount = account
                    origin.ethereumChainId = chainId
                case .solana(let publicKey):
                    guard let account = response.approvedAccounts.first(where: {
                        $0.coin == .solana && $0.normalizedAddress == publicKey
                    }) else { return false }
                    matched.insert(account)
                    if origin.solanaAccount == account { continue }
                    origin.solanaAccount = account
                case .disconnectEthereum:
                    origin.ethereumAccount = nil
                case .disconnectSolana:
                    origin.solanaAccount = nil
                }
                guard let revision = Self.nextRevision(in: &self.state) else { return false }
                if update.provider == .ethereum {
                    origin.revisions = Self.revisions(ethereum: revision, solana: origin.revisions.solana)
                } else {
                    origin.revisions = Self.revisions(ethereum: origin.revisions.ethereum, solana: revision)
                }
            }
            guard matched == Set(response.approvedAccounts) else { return false }
        case .ethereumChain(let chainId):
            guard let request = self.request(for: record), case .ethereum(let body) = request.body,
                  body.method == .addEthereumChain || body.method == .switchEthereumChain else { return false }
            guard response.approvedAccounts.isEmpty, Self.canonicalChainID(chainId) else { return false }
            guard origin.ethereumChainId != chainId else { return true }
            guard let revision = Self.nextRevision(in: &self.state) else { return false }
            origin.ethereumChainId = chainId
            origin.revisions = Self.revisions(ethereum: revision, solana: origin.revisions.solana)
        case .revokeSolana(let publicKey):
            guard response.approvedAccounts.isEmpty else { return false }
            guard origin.solanaAccount?.normalizedAddress == publicKey else { return true }
            guard let revision = Self.nextRevision(in: &self.state) else { return false }
            origin.solanaAccount = nil
            origin.revisions = Self.revisions(ethereum: origin.revisions.ethereum, solana: revision)
        }
        if state.origins[permission]?.revisions != origin.revisions {
            state.notifications.enqueue(permission, at: now)
        }
        self.state.origins[permission] = origin
        guard Self.makeRoomForAuthority(in: &state, excluding: permission, now: now) else { return false }
        return invalidateStaleRequests(permissions: [permission], excluding: record.handle, now: now, responses: responses)
    }

    static func canonicalChainID(_ value: String) -> Bool {
        guard let id = Int(hexString: value), id > 0 else { return false }
        return String.hex(id, withPrefix: true) == value
    }

    mutating func interruptNativeRecord(
        at index: Int,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool {
        let record = self.state.records[index]
        let response: Data
        switch record.state {
        case .completed:
            return true
        case .broadcastPrepared(_, _, let recoveryResponse, _):
            response = recoveryResponse
        case .pending, .claimed:
            guard let data = responses.interruptionResponseData(for: self.request(for: record)) else {
                return false
            }
            response = data
        }
        self.complete(at: index, response: response, date: now)
        return true
    }

    mutating func transitionExpiredPending(
        at index: Int,
        now: Date,
        continuousTime: TimeInterval,
        responses: ExtensionResponseEncoder
    ) -> PendingDeadlineTransition {
        let request = self.request(for: self.state.records[index])
        return Self.transitionExpiredPending(
            &self.state.records[index],
            request: request,
            now: now, continuousTime: continuousTime, responses: responses
        )
    }

    static func transitionExpiredPending(
        _ record: inout Record,
        request: SafariRequest?,
        now: Date,
        continuousTime: TimeInterval,
        responses: ExtensionResponseEncoder
    ) -> PendingDeadlineTransition {
        guard case .pending = record.state, let request else {
            return .unavailable
        }
        let deadline = record.approvalDeadline(now: now, continuousTime: continuousTime)
        guard deadline <= now else {
            return .active(request, deadline: deadline)
        }
        guard let responseData = responses.expirationResponseData(for: request) else {
            return .unavailable
        }
        record.complete(response: responseData, at: now)
        return .expired
    }

    static func validOrigin(_ origin: OriginState, sequence: Int) -> Bool {
        canonicalChainID(origin.ethereumChainId) &&
            origin.revisions.ethereum <= sequence && origin.revisions.solana <= sequence &&
            (origin.ethereumAccount.map { $0.isValid && $0.coin == .ethereum } ?? true) &&
            (origin.solanaAccount.map { $0.isValid && $0.coin == .solana } ?? true)
    }

    mutating func normalizeFutureDates(
        now: Date
    ) -> Bool {
        let futureLimit = now.addingTimeInterval(Self.futureSkew)
        var changed = false
        for index in state.records.indices {
            var record = state.records[index]
            if record.createdAt > (record.state.isUncommitted ? now : futureLimit) {
                record.createdAt = now
                if record.state.isUncommitted {
                    let lifetime = min(record.approvalLifetime, ExtensionBridge.requestTTL)
                    record.approvalCutoff = min(record.approvalCutoff, now.addingTimeInterval(lifetime))
                }
                changed = true
            }
            switch record.state {
            case .pending, .claimed, .broadcastPrepared:
                break
            case .completed(let since, let response, let acknowledged):
                if since > futureLimit {
                    record.state = .completed(
                        since: max(record.createdAt, now),
                        response: response,
                        acknowledged: acknowledged
                    )
                    changed = true
                }
            }
            state.records[index] = record
        }
        return changed
    }

    static func makeRoomForAdmission(
        _ incoming: Record,
        releasedAttempts: [ReleasedAttempt],
        in records: inout [Record],
        now: ClockSample
    ) -> [RequestHandle]? {
        guard let incomingBytes = retainedStorageBytes(incoming) else { return nil }
        var totalBytes = incomingBytes + releasedAttempts.count * ReleasedAttempt.storageCharge
        var originBytes = incomingBytes
        for attempt in releasedAttempts where attempt.originContext == incoming.authority.context {
            originBytes += ReleasedAttempt.storageCharge
        }
        var candidates = [(record: Record, bytes: Int, since: Date, index: Int)]()
        for (index, record) in records.enumerated() {
            guard let bytes = retainedStorageBytes(record) else { return nil }
            totalBytes += bytes
            if record.configurationKey == incoming.configurationKey {
                originBytes += bytes
            }
            if case .completed(let since, _, let acknowledged) = record.state,
               canRetireAdmissionRecord(record, now: now),
               acknowledged || record.purpose != .manualSwitch {
                candidates.append((record, bytes, since, index))
            }
        }
        candidates.sort {
            $0.since == $1.since ? $0.index < $1.index : $0.since < $1.since
        }
        var retired = Set<RequestHandle>()
        for candidate in candidates where
            originBytes > ExtensionBridge.maximumRetainedBytesPerOrigin &&
                candidate.record.configurationKey == incoming.configurationKey {
            retired.insert(candidate.record.handle)
            originBytes -= candidate.bytes
            totalBytes -= candidate.bytes
        }
        guard originBytes <= ExtensionBridge.maximumRetainedBytesPerOrigin else {
            return nil
        }
        for candidate in candidates where
            totalBytes > ExtensionBridge.maximumRetainedBytes &&
                !retired.contains(candidate.record.handle) {
            retired.insert(candidate.record.handle)
            totalBytes -= candidate.bytes
        }
        guard totalBytes <= ExtensionBridge.maximumRetainedBytes else { return nil }
        records.removeAll { retired.contains($0.handle) }
        return Array(retired)
    }

    static func retainedStorageBytes(_ record: Record) -> Int? {
        var metadata = record
        if record.state.isActive {
            metadata.complete(response: Data(), at: record.createdAt)
        }
        guard let data = try? ExtensionRequestProfileCodec.encode(metadata) else {
            return nil
        }
        guard record.state.isActive else { return data.count }
        let reservation = data.count + ExtensionBridge.maximumStoredRecordBytes + 32 * 1024
        guard let account = record.authorizedAccount else { return reservation }
        guard let accountSize = try? ExtensionRequestProfileCodec.encode(account).count else { return nil }
        return reservation + accountSize
    }

    static func canRetireAdmissionRecord(_ record: Record, now: ClockSample) -> Bool {
        record.pendingEthereumSettlement == nil &&
            now.passedRetryWindow(admittedAt: record.admissionCreatedAt, continuousTime: record.admissionContinuousTime)
    }

    mutating func releaseResponse(at index: Int, ownerDigest: Data, now: ClockSample) {
        let record = state.records.remove(at: index)
        let released = ReleasedAttempt(
            id: record.id, requestToken: record.requestToken, enqueueAttempt: record.enqueueAttempt,
            admissionCreatedAt: record.admissionCreatedAt, admissionContinuousTime: record.admissionContinuousTime,
            originContext: record.authority.context, ownerDigest: ownerDigest
        )
        if !released.expired(at: now) { state.releasedAttempts.append(released) }
        pruneDefaultOrigins()
    }

    static func receiptMatches(
        _ receipt: NativeDeliveryReceipt?,
        expected: ReceiptIdentity?
    ) -> Bool {
        guard let expected else { return receipt == nil }
        return receipt?.matches(
            nativeDeliveryNonce: expected.nativeDeliveryNonce,
            runtimeInstanceIdentifier: expected.runtimeInstanceIdentifier
        ) == true
    }

    struct Maintenance: Sendable {
        let changed: Bool
        let operationLocksToRemove: [RequestHandle]
    }

    struct ClockSample {
        private static let retryWindow = ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew

        let continuous: TimeInterval
        let wall: Date

        func passedWallRetryWindow(admittedAt: Date) -> Bool {
            wall.timeIntervalSince(admittedAt) >= Self.retryWindow
        }

        func passedRetryWindow(admittedAt: Date, continuousTime: TimeInterval) -> Bool {
            let start = continuous < continuousTime ? 0 : continuousTime
            return continuous.isFinite && continuous - start >= Self.retryWindow && passedWallRetryWindow(admittedAt: admittedAt)
        }
    }

    mutating func maintain(
        startedAt: ClockSample,
        checkedAt: ClockSample,
        recoveredReceiptExpired: (inout ExtensionRequestStoreFiles.ReceiptRetention, Record, Date) throws -> Bool,
        abandonedHandles: Set<RequestHandle>,
        responses: ExtensionResponseEncoder
    ) -> Maintenance? {
        let now = startedAt.wall
        var changed = false
        var locksToRemove = [RequestHandle]()
        var kept = [Record]()
        for var record in self.state.records {
            if deferredEthereumRequests.contains(record.handle) {
                kept.append(record)
                continue
            }
            if record.state.isUncommitted,
               record.remainingApprovalLifetime(at: startedAt.continuous) - record.approvalCutoff.timeIntervalSince(now) > 0.001,
               record.shortenApproval(to: record.approvalCutoff, now: now, continuousTime: startedAt.continuous) {
                changed = true
            }
            switch record.state {
            case .claimed:
                if abandonedHandles.contains(record.handle) {
                    if record.nativeApproval != nil {
                        guard let response = responses.interruptionResponseData(for: self.request(for: record)) else {
                            return nil
                        }
                        record.complete(response: response, at: now)
                    } else {
                        record.restorePendingClaim()
                    }
                    changed = true
                    locksToRemove.append(record.handle)
                }
            case .broadcastPrepared(_, _, let recoveryResponse, _):
                if abandonedHandles.contains(record.handle) {
                    record.complete(response: recoveryResponse, at: now)
                    changed = true
                    locksToRemove.append(record.handle)
                }
            case .pending, .completed:
                break
            }
            switch record.state {
            case .pending:
                let request = self.request(for: record)
                switch Self.transitionExpiredPending(
                    &record,
                    request: request,
                    now: checkedAt.wall, continuousTime: checkedAt.continuous, responses: responses
                ) {
                case .active:
                    break
                case .expired:
                    changed = true
                    if !locksToRemove.contains(record.handle) {
                        locksToRemove.append(record.handle)
                    }
                case .unavailable:
                    return nil
                }
                kept.append(record)
            case .completed:
                let expired: Bool
                if var retention = record.recoveredReceipt {
                    guard let receiptExpired = try? recoveredReceiptExpired(&retention, record, now) else {
                        deferredEthereumRequests.insert(record.handle)
                        kept.append(record)
                        continue
                    }
                    expired = receiptExpired
                    if retention != record.recoveredReceipt {
                        record.recoveredReceipt = retention
                        changed = true
                    }
                } else {
                    expired = record.storedResponseExpired(at: startedAt)
                }
                if expired, ExtensionRequestProfile.canRetireAdmissionRecord(record, now: startedAt) {
                    changed = true
                    locksToRemove.append(record.handle)
                } else {
                    if expired { expiredResponses.insert(record.handle) }
                    kept.append(record)
                }
            case .claimed, .broadcastPrepared:
                kept.append(record)
            }
        }
        self.state.records = kept
        changed = Self.expireMutationReceipts(in: &state, now: now) || changed
        changed = state.notifications.expire(at: now) || changed
        let previousCount = state.releasedAttempts.count
        state.releasedAttempts.removeAll { $0.expired(at: startedAt) }
        changed = pruneDefaultOrigins() || previousCount != state.releasedAttempts.count || changed
        return Maintenance(changed: changed, operationLocksToRemove: locksToRemove)
    }

    mutating func reconcileWalletAuthority(
        with ledger: WalletAuthorityRevocationLedger,
        customNetworkReset: UUID?,
        catalogOwnedChainIds: Set<Int>,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool? {
        guard state.revocationCursor != ledger.cursor || state.customNetworkReset != customNetworkReset else { return false }
        let removals: WalletAuthorityRevocationLedger.Removals
        if state.revocationCursor.epoch == ledger.epoch {
            guard state.revocationCursor.sequence <= ledger.sequence else { return nil }
            removals = ledger.removals(after: state.revocationCursor.sequence)
        } else {
            removals = .init(epoch: ledger.epoch, wallets: [], accounts: [], reset: true)
        }
        if !removals.isEmpty, revokeWalletAuthority(matching: removals, now: now, responses: responses) == nil { return nil }
        if let customNetworkReset, state.customNetworkReset != customNetworkReset {
            guard invalidateCustomNetworkRequests(catalogOwnedChainIds: catalogOwnedChainIds, now: now, responses: responses) else { return nil }
            var changedOrigins = Set<String>()
            for key in state.origins.keys.sorted() {
                guard var origin = state.origins[key], origin.ethereumChainId != "0x1",
                      let chainID = Int(hexString: origin.ethereumChainId), !catalogOwnedChainIds.contains(chainID) else { continue }
                guard let revision = Self.nextRevision(in: &state) else { return nil }
                origin.ethereumChainId = "0x1"
                origin.revisions = Self.revisions(ethereum: revision, solana: origin.revisions.solana)
                state.origins[key] = origin
                state.notifications.enqueue(key, at: now)
                changedOrigins.insert(key)
            }
            guard invalidateStaleRequests(permissions: changedOrigins, now: now, responses: responses) else { return nil }
        }
        state.customNetworkReset = customNetworkReset
        state.revocationCursor = ledger.cursor
        return true
    }

    mutating func revokeWalletAuthority(matching removal: WalletAuthorityRevocationLedger.Removals, now: Date, responses: ExtensionResponseEncoder) -> Bool? {
        var changedOrigins = Set<String>()
        for key in self.state.origins.keys.sorted() {
            guard var origin = self.state.origins[key] else { continue }
            let ethereum = origin.ethereumAccount.map(removal.matches) == true
            let solana = origin.solanaAccount.map(removal.matches) == true
            guard ethereum || solana else { continue }
            if ethereum {
                guard let revision = Self.nextRevision(in: &self.state) else {
                    return nil
                }
                origin.ethereumAccount = nil
                origin.revisions = Self.revisions(ethereum: revision, solana: origin.revisions.solana)
            }
            if solana {
                guard let revision = Self.nextRevision(in: &self.state) else {
                    return nil
                }
                origin.solanaAccount = nil
                origin.revisions = Self.revisions(ethereum: origin.revisions.ethereum, solana: revision)
            }
            self.state.origins[key] = origin
            state.notifications.enqueue(key, at: now)
            changedOrigins.insert(key)
        }
        guard invalidateStaleRequests(permissions: changedOrigins, now: now, responses: responses) else { return nil }
        var changed = !changedOrigins.isEmpty
        for index in self.state.records.indices {
            let record = self.state.records[index]
            guard record.state.isUncommitted, !deferredEthereumRequests.contains(record.handle),
                  let request = record.state.request,
                  Self.removalInvalidates(request, matching: removal) else { continue }
            guard rejectStaleRequest(at: index, now: now, responses: responses) else { return nil }
            changed = true
        }
        return changed
    }

    mutating func admit(_ record: Record) -> [RequestHandle]? {
        let now = ClockSample(continuous: record.admissionContinuousTime, wall: record.admissionCreatedAt)
        guard let retiredHandles = Self.makeRoomForAdmission(
            record, releasedAttempts: state.releasedAttempts, in: &state.records, now: now
        ) else {
            return nil
        }
        state.records.append(record)
        Self.expireMutationReceipts(in: &state, now: now.wall)
        if !retiredHandles.isEmpty { pruneDefaultOrigins() }
        return retiredHandles
    }

    mutating func revokeProvider(
        configurationKey: String,
        provider: InpageProvider,
        attempt: String,
        expected: RequestAuthorityVersion,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool {
        let configurationKey = state.permissionKey(configurationKey)
        guard Self.pinOrigin(in: &state, configurationKey: configurationKey, now: now),
              let revision = Self.nextRevision(in: &state),
              var origin = state.origins[configurationKey] else { return false }
        if provider == .ethereum {
            origin.ethereumAccount = nil
            origin.revisions = Self.revisions(ethereum: revision, solana: origin.revisions.solana)
        } else {
            origin.solanaAccount = nil
            origin.revisions = Self.revisions(ethereum: origin.revisions.ethereum, solana: revision)
        }
        state.origins[configurationKey] = origin
        state.notifications.enqueue(configurationKey, at: now)
        state.mutationReceipts.append(.init(
            configurationKey: configurationKey, provider: provider,
            attempt: attempt, expected: expected, createdAt: now
        ))
        while state.mutationReceipts.count > Self.maximumMutationReceipts ||
            (try? ExtensionRequestProfileCodec.encode(state.mutationReceipts).count).map({ $0 > Self.maximumMutationReceiptBytes }) == true {
            state.mutationReceipts.removeFirst()
        }
        guard Self.makeRoomForAuthority(in: &state, excluding: configurationKey, now: now) else { return false }
        return invalidateStaleRequests(permissions: [configurationKey], now: now, responses: responses)
    }

    static func resetAuthorityState(
        _ stored: State,
        expectedIdentifier: UUID?
    ) -> State? {
        guard stored.schemaVersion == Self.profileSchemaVersion,
              stored.workflowVersion == ExtensionBridge.workflowVersion,
              stored.profileIdentifier == expectedIdentifier,
              stored.authoritySequence >= 0, stored.authoritySequence < Self.maximumRevision,
              stored.records.allSatisfy({
                  $0.revisions.ethereum <= stored.authoritySequence && $0.revisions.solana <= stored.authoritySequence
              }) else { return nil }
        let referencedOrigins = stored.referencedPermissions
        guard referencedOrigins.allSatisfy(Self.validPermissionKey),
              referencedOrigins.count <= Self.maximumOrigins else { return nil }

        var state = stored
        guard let revision = Self.nextRevision(in: &state) else { return nil }
        state.reclaimedAuthorityRevision = revision
        let disconnected = OriginState(revisions: Self.revisions(ethereum: revision, solana: revision))
        state.origins = Dictionary(uniqueKeysWithValues: referencedOrigins.map { ($0, disconnected) })
        state.unreadableOriginKeys = nil
        return state
    }
}

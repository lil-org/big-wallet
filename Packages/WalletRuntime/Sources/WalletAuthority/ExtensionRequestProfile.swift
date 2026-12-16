import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation
import CryptoKit

struct ExtensionRequestProfile: Sendable {
    var state: State
    var deferredEthereumRequests = Set<RequestHandle>()
    var ethereumRequestsWithoutEvidence = Set<RequestHandle>()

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
        let bodyData: Data
        let body: SafariRequest.Body

        private enum CodingKeys: String, CodingKey, Sendable {
            case name, provider, admissionDeadlineMilliseconds, bodyData
        }

        init?(request: SafariRequest, body: [String: Any]) {
            guard let bodyData = ExtensionBridge.payloadData(body, options: [.sortedKeys]) else { return nil }
            name = request.name
            provider = request.provider
            admissionDeadlineMilliseconds = request.admissionDeadlineMilliseconds
            self.bodyData = bodyData
            self.body = request.body
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            provider = try values.decode(InpageProvider.self, forKey: .provider)
            admissionDeadlineMilliseconds = try values.decode(Int.self, forKey: .admissionDeadlineMilliseconds)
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
                authorizedAccount: record.authorizedAccount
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
        var authoritySequence: Int
        var reclaimedAuthorityRevision: Int
        var origins: [String: OriginState]
        var mutationReceipts: [MutationReceipt]
        var records: [Record]
        var permissionDecodingFailed = false

        private enum CodingKeys: String, CodingKey, Sendable {
            case schemaVersion, workflowVersion, profileIdentifier, authorityEpoch, revocationCursor
            case authoritySequence, reclaimedAuthorityRevision, origins, mutationReceipts, records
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
            records = []
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
            workflowVersion = try values.decode(Int.self, forKey: .workflowVersion)
            profileIdentifier = try values.decodeIfPresent(UUID.self, forKey: .profileIdentifier)
            authorityEpoch = try values.decode(UUID.self, forKey: .authorityEpoch)
            revocationCursor = try values.decode(WalletAuthorityRevocationLedger.Cursor.self, forKey: .revocationCursor)
            authoritySequence = try values.decode(Int.self, forKey: .authoritySequence)
            reclaimedAuthorityRevision = try values.decode(Int.self, forKey: .reclaimedAuthorityRevision)
            mutationReceipts = try values.decode([MutationReceipt].self, forKey: .mutationReceipts)
            records = try values.decode([Record].self, forKey: .records)
            if let decodedOrigins = try? values.decode([String: OriginState].self, forKey: .origins) {
                origins = decodedOrigins
            } else {
                origins = [:]
                permissionDecodingFailed = true
            }
        }
    }

    struct OriginState: Codable, Sendable {
        var ethereumAccount: WalletAccountDescriptor?
        var ethereumChainId = "0x1"
        var solanaAccount: WalletAccountDescriptor?
        var revisions: ProviderRevisions
    }

    struct MutationReceipt: Codable, Sendable {
        let configurationKey: String
        let provider: InpageProvider
        let attempt: String
        let expected: RequestAuthorityVersion
        let createdAt: Date
    }

    struct Record: Codable, Sendable {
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
        let responseOwner: NativeRequestContext.ResponseOwner
        let host: String
        let configurationKey: String
        let requestFingerprint: Data
        let authority: RequestAuthorityVersion
        let nonceIssuanceGeneration: UInt64?
        let authorizedAccount: WalletAccountDescriptor?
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

    static let profileSchemaVersion = 9
    static let maximumProfileBytes =
        ExtensionBridge.maximumRetainedBytes + ExtensionRequestProfile.maximumAuthorityBytes + ExtensionRequestProfile.maximumMutationReceiptBytes + 64 * 1024
    static let maximumOrigins = 512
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

    static func removalInvalidates(_ request: SafariRequest, matching removal: WalletAuthorityRemoval) -> Bool {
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

    static func validConfigurationKey(_ value: String) -> Bool {
        guard value.utf8.count <= 4_096, let url = URL(string: value) else { return false }
        let host: String
        if url.scheme == "file" { host = value }
        else if let separator = value.range(of: "://") { host = String(value[separator.upperBound...]) }
        else { return false }
        return ExtensionBridge.isValidIdentity(host: host, configurationKey: value)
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
        let origin = profile.origins[configurationKey]
        let context = Data(SHA256.hash(data: Data(
            (profile.authorityEpoch.uuidString.lowercased() + "\n" + configurationKey).utf8
        ))).map { String(format: "%02x", $0) }.joined()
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
        if profile.origins[configurationKey] != nil { return true }
        profile.origins[configurationKey] = .init(revisions: revisions(
            ethereum: profile.reclaimedAuthorityRevision, solana: profile.reclaimedAuthorityRevision
        ))
        return makeRoomForAuthority(in: &profile, excluding: configurationKey)
    }

    static func makeRoomForAuthority(in profile: inout State, excluding configurationKey: String? = nil) -> Bool {
        if authorityFits(profile.origins) { return true }
        let referenced = Set(profile.records.map(\.configurationKey) + profile.mutationReceipts.map(\.configurationKey))
        let removable = profile.origins.filter { key, origin in
            key != configurationKey && !referenced.contains(key) &&
                origin.ethereumAccount == nil && origin.solanaAccount == nil
        }.map(\.key).sorted()
        guard !removable.isEmpty, let revision = nextRevision(in: &profile) else { return false }
        profile.reclaimedAuthorityRevision = revision
        for key in removable {
            profile.origins.removeValue(forKey: key)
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
        for index in self.state.records.indices {
            let record = self.state.records[index]
            guard record.configurationKey == configurationKey, record.handle != excluding,
                  !deferredEthereumRequests.contains(record.handle) else { continue }
            switch record.state {
            case .pending, .claimed:
                guard !Self.authorityIsCurrent(record, in: self.state) else { continue }
                guard let request = self.request(for: record),
                      let response = responses.boundedResponseData(ResponseToExtension(
                        for: request, payload: .error(.init(messageKey: .providerNotReady, code: 4100))
                      ), request: request) else { return false }
                self.complete(at: index, response: response, date: now)
            case .broadcastPrepared, .completed:
                break
            }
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
        guard var origin = self.state.origins[record.configurationKey] else { return false }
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
        self.state.origins[record.configurationKey] = origin
        guard Self.makeRoomForAuthority(in: &state, excluding: record.configurationKey) else { return false }
        return invalidateStaleRequests(configurationKey: record.configurationKey, excluding: record.handle, now: now, responses: responses)
    }

    static func canonicalChainID(_ value: String) -> Bool {
        guard let id = Int(hexString: value), id > 0 else { return false }
        return String.hex(id, withPrefix: true) == value
    }

    static func manualSwitchRequestsFit(
        _ requests: [ManualSwitchRequest]
    ) -> Bool {
        guard requests.count <= ExtensionBridge.maximumRequests else { return false }
        let descriptors = requests.map { request in
            var descriptor = request.json
            descriptor["state"] = ManualSwitchRequestState.completed.rawValue
            return descriptor
        }
        return ExtensionBridge.payloadData([
            "id": Int.min,
            "requests": descriptors,
        ]).map { $0.count <= ExtensionBridge.maximumManualSwitchResponseBytes } ?? false
    }

    static func isManualSwitch(_ record: Record, in profile: ExtensionRequestProfile) -> Bool {
        if let request = profile.request(for: record) {
            return request.name == "switchAccount" && request.provider == .unknown
        }
        return record.state.responseData.flatMap {
            ExtensionRequestProfileCodec.decodeResponseData($0, id: record.id)
        }?.name == "switchAccount"
    }

    static func manualSwitchRequest(_ record: Record) -> ManualSwitchRequest {
        let state: ManualSwitchRequestState
        switch record.state {
        case .completed:
            state = .completed
        case .claimed, .broadcastPrepared:
            state = .approved
        case .pending:
            state = .pending
        }
        return .init(
            handle: record.handle,
            host: record.host,
            configurationKey: record.configurationKey,
            revisions: record.revisions,
            state: state
        )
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
        in records: inout [Record],
        now: Date
    ) -> [RequestHandle]? {
        guard let incomingBytes = retainedStorageBytes(incoming) else { return nil }
        var totalBytes = incomingBytes
        var originBytes = incomingBytes
        var candidates = [(record: Record, bytes: Int, since: Date, index: Int)]()
        for (index, record) in records.enumerated() {
            guard let bytes = retainedStorageBytes(record) else { return nil }
            totalBytes += bytes
            if record.configurationKey == incoming.configurationKey {
                originBytes += bytes
            }
            if case .completed(let since, let response, let acknowledged) = record.state,
               canRetireAdmissionRecord(record, now: now),
               acknowledged || ExtensionRequestProfileCodec.decodeResponseData(response, id: record.id)?.name != "switchAccount" {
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
        return data.count + (record.state.isActive
            ? ExtensionBridge.maximumStoredRecordBytes + 32 * 1024
            : 0)
    }

    static func canRetireAdmissionRecord(_ record: Record, now: Date) -> Bool {
        let retryWindow = ExtensionBridge.requestTTL + Self.futureSkew
        return record.pendingEthereumSettlement == nil && record.admissionCreatedAt.addingTimeInterval(retryWindow) <= now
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
        let continuous: TimeInterval
        let wall: Date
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
            case .completed(let since, _, _):
                let expired: Bool
                if var retention = record.recoveredReceipt {
                    expired = (try? recoveredReceiptExpired(&retention, record, now)) == true
                    if retention != record.recoveredReceipt {
                        record.recoveredReceipt = retention
                        changed = true
                    }
                } else {
                    expired = now.timeIntervalSince(since) >= ExtensionBridge.responseExpiry
                }
                if expired, ExtensionRequestProfile.canRetireAdmissionRecord(record, now: now) {
                    changed = true
                    locksToRemove.append(record.handle)
                } else {
                    kept.append(record)
                }
            case .claimed, .broadcastPrepared:
                kept.append(record)
            }
        }
        self.state.records = kept
        changed = Self.expireMutationReceipts(in: &state, now: now) || changed
        return Maintenance(changed: changed, operationLocksToRemove: locksToRemove)
    }

    mutating func reconcileWalletAuthority(
        with ledger: WalletAuthorityRevocationLedger,
        now: Date,
        responses: ExtensionResponseEncoder
    ) -> Bool? {
        let removals: [WalletAuthorityRemoval]
        if state.revocationCursor.epoch == ledger.epoch {
            guard state.revocationCursor.sequence <= ledger.sequence else { return nil }
            guard state.revocationCursor.sequence != ledger.sequence else { return false }
            removals = ledger.removals(after: state.revocationCursor.sequence)
        } else {
            let connectedAccounts = state.origins.values.flatMap {
                [$0.ethereumAccount, $0.solanaAccount].compactMap { $0 }
            }
            let admittedAccounts = state.records.compactMap(\.authorizedAccount)
            removals = [.accounts(Set(connectedAccounts + admittedAccounts))]
        }
        for removal in removals {
            guard revokeWalletAuthority(matching: removal, now: now, responses: responses) != nil else { return nil }
        }
        state.revocationCursor = ledger.cursor
        return true
    }

    mutating func revokeWalletAuthority(matching removal: WalletAuthorityRemoval, now: Date, responses: ExtensionResponseEncoder) -> Bool? {
        var changedOrigins = [String]()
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
            changedOrigins.append(key)
        }
        for key in changedOrigins {
            guard self.invalidateStaleRequests(configurationKey: key, excluding: nil, now: now, responses: responses) else {
                return nil
            }
        }
        var changed = !changedOrigins.isEmpty
        for index in self.state.records.indices {
            let record = self.state.records[index]
            guard !deferredEthereumRequests.contains(record.handle) else { continue }
            switch record.state {
            case .pending, .claimed:
                guard let request = self.request(for: record),
                      Self.removalInvalidates(request, matching: removal) else { continue }
                guard let response = responses.boundedResponseData(ResponseToExtension(
                    for: request, payload: .error(.init(messageKey: .providerNotReady, code: 4100))
                ), request: request) else { return nil }
                self.complete(at: index, response: response, date: now)
                changed = true
            case .broadcastPrepared, .completed:
                break
            }
        }
        return changed
    }

    mutating func admit(
        _ record: Record,
        now: Date
    ) -> [RequestHandle]? {
        guard let retiredHandles = Self.makeRoomForAdmission(record, in: &state.records, now: now) else {
            return nil
        }
        state.records.append(record)
        Self.expireMutationReceipts(in: &state, now: now)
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
        state.mutationReceipts.append(.init(
            configurationKey: configurationKey, provider: provider,
            attempt: attempt, expected: expected, createdAt: now
        ))
        while state.mutationReceipts.count > Self.maximumMutationReceipts ||
            (try? ExtensionRequestProfileCodec.encode(state.mutationReceipts).count).map({ $0 > Self.maximumMutationReceiptBytes }) == true {
            state.mutationReceipts.removeFirst()
        }
        guard Self.makeRoomForAuthority(in: &state, excluding: configurationKey) else { return false }
        return invalidateStaleRequests(configurationKey: configurationKey, excluding: nil, now: now, responses: responses)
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
        let referencedOrigins = Set(stored.records.map(\.configurationKey) + stored.mutationReceipts.map(\.configurationKey))
        guard referencedOrigins.allSatisfy(Self.validConfigurationKey),
              referencedOrigins.count <= Self.maximumOrigins else { return nil }

        var state = stored
        guard let revision = Self.nextRevision(in: &state) else { return nil }
        state.reclaimedAuthorityRevision = revision
        let disconnected = OriginState(revisions: Self.revisions(ethereum: revision, solana: revision))
        state.origins = Dictionary(uniqueKeysWithValues: referencedOrigins.map { ($0, disconnected) })
        state.permissionDecodingFailed = false
        return state
    }
}

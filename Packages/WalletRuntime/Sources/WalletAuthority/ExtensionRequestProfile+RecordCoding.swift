import Foundation
import WalletDomain

extension ExtensionRequestProfile.Record: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, profileIdentifier, enqueueAttempt, requestToken, responseOwnerDigest, purpose, configurationKey
        case requestFingerprint, authority, nonceIssuanceGeneration, admissionCreatedAt, admissionContinuousTime
        case approvalCutoff, approvalLifetime, createdAt, state, nativeDeliveryNonce
        case replacementNonce, claimedReviewNonce, pendingEthereumSettlement, recoveredReceipt
    }

    private enum StoredState: Codable {
        typealias Payload = ExtensionRequestProfile.ActiveRequestPayload

        case pending(request: Payload, approval: PendingApproval)
        case claimed(claimID: UUID, request: Payload, approval: ClaimedApproval)
        case broadcastPrepared(claimID: UUID, request: Payload, recoveryResponse: Data, approval: BroadcastApproval)
        case completed(since: Date, response: Data, acknowledged: Bool)
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try fields.decode(Int.self, forKey: .id),
            profileIdentifier: try fields.decodeIfPresent(UUID.self, forKey: .profileIdentifier),
            enqueueAttempt: try fields.decode(String.self, forKey: .enqueueAttempt),
            requestToken: try fields.decode(UUID.self, forKey: .requestToken),
            responseOwnerDigest: try fields.decode(Data.self, forKey: .responseOwnerDigest),
            purpose: try fields.decode(Purpose.self, forKey: .purpose),
            configurationKey: try fields.decode(String.self, forKey: .configurationKey),
            requestFingerprint: try fields.decode(Data.self, forKey: .requestFingerprint),
            authority: try fields.decode(RequestAuthorityVersion.self, forKey: .authority),
            nonceIssuanceGeneration: try fields.decodeIfPresent(UInt64.self, forKey: .nonceIssuanceGeneration),
            admissionCreatedAt: try fields.decode(Date.self, forKey: .admissionCreatedAt),
            admissionContinuousTime: try fields.decode(TimeInterval.self, forKey: .admissionContinuousTime),
            approvalCutoff: try fields.decode(Date.self, forKey: .approvalCutoff),
            approvalLifetime: try fields.decode(TimeInterval.self, forKey: .approvalLifetime),
            createdAt: try fields.decode(Date.self, forKey: .createdAt),
            state: try Self.decodeState(fields),
            nativeDeliveryNonce: try fields.decode(NativeDeliveryNonce.self, forKey: .nativeDeliveryNonce)
        )
    }

    private static func decodeState(_ fields: KeyedDecodingContainer<CodingKeys>) throws -> State {
        let stored = try fields.decode(StoredState.self, forKey: .state)
        let replacement = try fields.decodeIfPresent(ReplacementNonce.self, forKey: .replacementNonce)
        let reviewed = try fields.decodeIfPresent(ReplacementNonce.self, forKey: .claimedReviewNonce)
        let settlement = try fields.decodeIfPresent(PendingEthereumSettlement.self, forKey: .pendingEthereumSettlement)
        let receipt = try fields.decodeIfPresent(EthereumNonceJournal.ReceiptRetention.self, forKey: .recoveredReceipt)
        func invalidPhase() -> DecodingError {
            .dataCorruptedError(forKey: .state, in: fields, debugDescription: "Fields do not match request phase")
        }
        switch stored {
        case .pending(let request, let approval):
            guard reviewed == nil, settlement == nil, receipt == nil else { throw invalidPhase() }
            return .pending(request: request, approval: approval, replacementNonce: replacement)
        case .claimed(let id, let request, let approval):
            guard settlement == nil, receipt == nil else { throw invalidPhase() }
            return .claimed(Claim(id: id, payload: request, reviewedNonce: reviewed, replacementNonce: replacement), approval: approval)
        case .broadcastPrepared(let id, let request, let response, let approval):
            guard settlement == nil, receipt == nil else { throw invalidPhase() }
            return .broadcastPrepared(Claim(id: id, payload: request, reviewedNonce: reviewed, replacementNonce: replacement),
                                      recoveryResponse: response, approval: approval)
        case .completed(let since, let response, let acknowledged):
            guard replacement == nil, reviewed == nil else { throw invalidPhase() }
            return .completed(Completion(since: since, response: response, acknowledged: acknowledged,
                                         pendingEthereumSettlement: settlement, recoveredReceipt: receipt))
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encodeIfPresent(profileIdentifier, forKey: .profileIdentifier)
        try fields.encode(enqueueAttempt, forKey: .enqueueAttempt)
        try fields.encode(requestToken, forKey: .requestToken)
        try fields.encode(responseOwnerDigest, forKey: .responseOwnerDigest)
        try fields.encode(purpose, forKey: .purpose)
        try fields.encode(configurationKey, forKey: .configurationKey)
        try fields.encode(requestFingerprint, forKey: .requestFingerprint)
        try fields.encode(authority, forKey: .authority)
        try fields.encodeIfPresent(nonceIssuanceGeneration, forKey: .nonceIssuanceGeneration)
        try fields.encode(admissionCreatedAt, forKey: .admissionCreatedAt)
        try fields.encode(admissionContinuousTime, forKey: .admissionContinuousTime)
        try fields.encode(approvalCutoff, forKey: .approvalCutoff)
        try fields.encode(approvalLifetime, forKey: .approvalLifetime)
        try fields.encode(createdAt, forKey: .createdAt)
        try fields.encode(nativeDeliveryNonce, forKey: .nativeDeliveryNonce)
        try fields.encodeIfPresent(replacementNonce, forKey: .replacementNonce)
        let stored: StoredState
        switch state {
        case .pending(let request, let approval, _):
            stored = .pending(request: request, approval: approval)
        case .claimed(let claim, let approval):
            try fields.encodeIfPresent(claim.reviewedNonce, forKey: .claimedReviewNonce)
            stored = .claimed(claimID: claim.id, request: claim.payload, approval: approval)
        case .broadcastPrepared(let claim, let response, let approval):
            try fields.encodeIfPresent(claim.reviewedNonce, forKey: .claimedReviewNonce)
            stored = .broadcastPrepared(claimID: claim.id, request: claim.payload, recoveryResponse: response, approval: approval)
        case .completed(let completion):
            try fields.encodeIfPresent(completion.pendingEthereumSettlement, forKey: .pendingEthereumSettlement)
            try fields.encodeIfPresent(completion.recoveredReceipt, forKey: .recoveredReceipt)
            stored = .completed(since: completion.since, response: completion.response, acknowledged: completion.acknowledged)
        }
        try fields.encode(stored, forKey: .state)
    }
}

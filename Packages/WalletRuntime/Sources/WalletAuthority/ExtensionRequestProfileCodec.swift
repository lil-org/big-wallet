import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation
import CryptoKit

struct ExtensionRequestProfileCodec: Sendable {
    typealias ProfileState = ExtensionRequestProfile.State
    typealias OriginState = ExtensionRequestProfile.OriginState
    typealias ValidatedProfile = ExtensionRequestProfile

    private var cachedProfile: (digest: SHA256.Digest, profile: ValidatedProfile)?
    private var evictionScheduled = false

    mutating func scheduleEvictionIfNeeded(_ schedule: () -> Void) {
        guard cachedProfile != nil, !evictionScheduled else { return }
        evictionScheduled = true
        schedule()
    }

    mutating func evict() {
        cachedProfile = nil
        evictionScheduled = false
    }

    mutating func invalidate() {
        cachedProfile = nil
    }

    static func bind(
        _ ingress: ExtensionBridge.Ingress, authority: RequestAuthoritySnapshot
    ) -> (request: SafariRequest, payload: ExtensionRequestProfile.ActiveRequestPayload)? {
        let request = ingress.request
        if ingress.authority != authority.version {
            var raw = ingress.canonicalPayload.json
            raw["authority"] = authority.version.json
            guard ExtensionBridge.isPayloadWithinLimit(raw) else { return nil }
        }
        guard let body = ingress.canonicalPayload.objectValue(forKey: "body")?.json else { return nil }
        var bound = request
        bound.authority = authority.version
        bound.authorizedAccount = nil
        bound.authorizedEthereumChainId = nil
        bound.accountSelectionContext = request.usesAccountSelectionContext ? .init(authority: authority) : nil
        switch request.body {
        case .ethereum:
            bound.authorizedAccount = authority.ethereumAccount
            bound.authorizedEthereumChainId = authority.ethereumChainId
        case .solana:
            bound.authorizedAccount = authority.solanaAccount
        case .unknown:
            break
        }
        guard let payload = ExtensionRequestProfile.ActiveRequestPayload(request: bound, body: body) else { return nil }
        return (bound, payload)
    }

    private func resetAuthority(
        _ stored: ProfileState,
        expectedIdentifier: UUID?
    ) -> ValidatedProfile? {
        guard let state = ExtensionRequestProfile.resetAuthorityState(stored, expectedIdentifier: expectedIdentifier) else { return nil }
        return validate(state, expectedIdentifier: expectedIdentifier)
    }

    private func permissionsAreValid(_ profile: ProfileState) -> Bool {
        guard profile.unreadableOriginKeys == nil,
              profile.origins.count <= ExtensionRequestProfile.maximumOrigins,
              (try? Self.encode(profile.origins).count).map({ $0 <= ExtensionRequestProfile.maximumAuthorityBytes }) == true,
              profile.origins.allSatisfy({ key, origin in
                  ExtensionRequestProfile.validPermissionKey(key) &&
                      ExtensionRequestProfile.validOrigin(origin, sequence: profile.authoritySequence)
              }),
              profile.mutationReceipts.allSatisfy({ profile.origins[$0.configurationKey] != nil }) else { return false }
        return profile.records.allSatisfy { record in
            guard profile.origins[profile.permissionKey(record.configurationKey)] != nil else { return false }
            switch record.state {
            case .pending, .claimed:
                return ExtensionRequestProfile.authorityStatus(record, in: profile) != .inconsistentGrant
            case .broadcastPrepared, .completed:
                return true
            }
        }
    }

    private func validate(
        _ profile: ProfileState,
        expectedIdentifier: UUID?
    ) -> ValidatedProfile? {
        let active = profile.records.filter(\.state.isActive)
        guard profile.schemaVersion == ExtensionRequestProfile.profileSchemaVersion,
              profile.workflowVersion == ExtensionBridge.workflowVersion,
              profile.profileIdentifier == expectedIdentifier,
              profile.revocationCursor.sequence >= 0,
              permissionsAreValid(profile),
              profile.authoritySequence >= 0, profile.authoritySequence <= ExtensionRequestProfile.maximumRevision,
              profile.reclaimedAuthorityRevision >= 0,
              profile.reclaimedAuthorityRevision <= profile.authoritySequence,
              profile.mutationReceipts.count <= ExtensionRequestProfile.maximumMutationReceipts,
              Set(profile.mutationReceipts.map(\.attempt)).count == profile.mutationReceipts.count,
              profile.mutationReceipts.allSatisfy({ receipt in
                  ExtensionRequestProfile.validPermissionKey(receipt.configurationKey) &&
                    (receipt.provider == .ethereum || receipt.provider == .solana) &&
                    ExtensionBridge.isValidEnqueueAttempt(receipt.attempt) &&
                    receipt.createdAt.timeIntervalSince1970.isFinite &&
                    receipt.expected.context == (ExtensionRequestProfile.isFilePermission(receipt.configurationKey)
                        ? String(receipt.configurationKey.dropFirst(6)) : profile.authorityContext(receipt.configurationKey))
              }),
              (try? Self.encode(profile.mutationReceipts).count).map({ $0 <= ExtensionRequestProfile.maximumMutationReceiptBytes }) == true,
              active.count <= ExtensionBridge.maximumRequests,
              Dictionary(grouping: active, by: \.configurationKey).values.allSatisfy({
                  $0.count <= ExtensionBridge.maximumRequestsPerHost
              }),
              profile.releasedAttempts.count <= ExtensionBridge.maximumRetainedBytes / ExtensionRequestProfile.ReleasedAttempt.storageCharge else {
            return nil
        }
        var tokens = Set<UUID>()
        var attempts = Set<String>()
        var charges = [String: Int]()
        for released in profile.releasedAttempts {
            charges[released.originContext, default: 0] += ExtensionRequestProfile.ReleasedAttempt.storageCharge
            guard released.isValid, tokens.insert(released.requestToken).inserted,
                  attempts.insert(released.enqueueAttempt).inserted,
                  charges[released.originContext, default: 0] <= ExtensionBridge.maximumRetainedBytesPerOrigin else { return nil }
        }
        let maximumLifetime = ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew
        for record in profile.records {
            guard record.profileIdentifier == expectedIdentifier,
                  tokens.insert(record.requestToken).inserted,
                  tokens.insert(record.nativeDeliveryNonce.value).inserted,
                  attempts.insert(record.enqueueAttempt).inserted,
                  record.responseOwnerDigest.count == SHA256.Digest.byteCount,
                  record.authority.context == ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: record.configurationKey).version.context,
                  record.authorizedAccount.map(\.isValid) ?? true,
                  record.revisions.ethereum <= profile.authoritySequence,
                  record.revisions.solana <= profile.authoritySequence,
                  (record.claimedApproval?.deadline).map({ $0.timeIntervalSince1970.isFinite }) ?? true,
                  ExtensionRequestProfile.validConfigurationKey(record.configurationKey),
                  ExtensionBridge.isValidEnqueueAttempt(record.enqueueAttempt),
                  record.admissionContinuousTime.isFinite, record.admissionContinuousTime >= 0,
                  record.approvalLifetime >= 0, record.approvalLifetime <= maximumLifetime,
                  record.approvalCutoff.timeIntervalSince1970.isFinite,
                  record.approvalCutoff <= record.admissionCreatedAt.addingTimeInterval(maximumLifetime),
                  record.createdAt <= record.admissionCreatedAt,
                  record.nativeApproval.map({
                      $0.approvedAt.timeIntervalSince1970.isFinite &&
                        $0.approvedAt >= record.createdAt
                  }) ?? true,
                  record.nativeExecutionContext.map({ context in
                      context.observedAt.timeIntervalSince1970.isFinite &&
                        context.executionDeadline.timeIntervalSince1970.isFinite &&
                        record.nativeApproval.map {
                            context.observedAt >= $0.approvedAt
                      } == true &&
                        context.executionDeadline >= context.observedAt
                  }) ?? true,
                  record.nativeDeliveryReceipt.map({
                      $0.nativeDeliveryNonce == record.nativeDeliveryNonce &&
                        $0.owner.isValid
                  }) ?? true else {
                return nil
            }
            if let claimed = record.claimedReviewNonce {
                switch record.state {
                case .claimed, .broadcastPrepared: break
                default: return nil
                }
                guard claimed.isValid, claimed.popupDraft != nil || record.replacementNonce.map({ $0.networkDigest == claimed.networkDigest }) != false else {
                    return nil
                }
            }
            if record.claimedReviewNonce != nil || record.replacementNonce != nil {
                guard record.replacementNonce?.isValid != false, record.authorizedAccount?.coin == .ethereum,
                      let payload = record.state.request, case .ethereum(let body) = payload.body,
                      body.method == .signTransaction else { return nil }
            }
            if let payload = record.state.request {
                let ethereumTransaction = payload.provider == .ethereum && payload.name == SafariRequest.Ethereum.Method.signTransaction.rawValue
                guard record.purpose == .init(provider: payload.provider, name: payload.name),
                      record.approvalCutoff <= payload.request(for: record).admissionDeadline,
                      (record.nonceIssuanceGeneration != nil) == ethereumTransaction,
                      let object = payload.wireObject(for: record),
                      let data = ExtensionBridge.payloadData(object, options: [.sortedKeys]),
                      data.count <= ExtensionBridge.maximumPayloadBytes,
                      ExtensionBridge.correlationFingerprint(object) == record.requestFingerprint,
                      ExtensionBridge.admissionDeadlineDisposition(
                          payload.request(for: record).admissionDeadline,
                          now: record.admissionCreatedAt
                      ) == .admissible else {
                    return nil
                }
            }
            if let receipt = record.pendingEthereumSettlement {
                guard record.nonceIssuanceGeneration != nil, case .completed = record.state,
                      receipt.protectedAtUptime.isFinite, receipt.protectedAtUptime >= 0,
                      ExtensionBridge.admissionDeadlineDisposition(receipt.settlement.admissionDeadline, now: record.admissionCreatedAt) == .admissible
                else { return nil }
            }
            if let retention = record.recoveredReceipt {
                guard record.nonceIssuanceGeneration != nil, case .completed = record.state,
                      retention.protectedAtUptime.map({ $0.isFinite && $0 >= 0 }) != false,
                      ExtensionBridge.admissionDeadlineDisposition(retention.admissionDeadline, now: record.admissionCreatedAt) == .admissible else { return nil }
            }
            if let responseData = record.state.responseData {
                guard let decoded = Self.decodeResponseData(responseData, id: record.id),
                      record.purpose == .init(provider: decoded.provider, name: decoded.name),
                      record.pendingEthereumSettlement?.settlement.matches(decoded, encoded: responseData) != false else { return nil }
            }
            switch record.state {
            case .completed(let since, _, _):
                guard since >= record.createdAt else { return nil }
            case .pending, .claimed, .broadcastPrepared:
                break
            }
        }
        return ValidatedProfile(state: profile)
    }

    static func responseJSON(_ data: Data, id: Int) -> [String: Any]? {
        validatedResponse(data, id: id)?.json
    }

    static func checkpointHash(in response: [String: Any], allowResult: Bool = true) -> String? {
        guard response["provider"] as? String == InpageProvider.ethereum.rawValue,
              response["name"] as? String == SafariRequest.Ethereum.Method.signTransaction.rawValue,
              response["approvalCommitted"] as? Bool == true else { return nil }
        let value: String?
        if let error = response["error"] as? [String: Any] {
            guard error["code"] as? Int == ProviderResponseError.transactionSubmissionUnknownCode,
                  let context = error["data"] as? [String: Any] else { return nil }
            value = context["transactionHash"] as? String
        } else {
            value = allowResult ? response["result"] as? String : nil
        }
        guard let hash = value?.lowercased(), hash.hasPrefix("0x"), hash.utf8.count == 66,
              WalletEncoding.hexData(hash)?.count == 32 else { return nil }
        return hash
    }

    static func decodeResponseData(_ data: Data, id: Int) -> ResponseToExtension? {
        validatedResponse(data, id: id)?.response
    }

    private static func validatedResponse(_ data: Data, id: Int) -> (json: [String: Any], response: ResponseToExtension)? {
        guard data.count <= ExtensionBridge.maximumPayloadBytes,
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decoded = ResponseToExtension(json: response),
              decoded.id == id else { return nil }
        return (response, decoded)
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    struct DecodedProfile: Sendable {
        let profile: ExtensionRequestProfile
        let resetOrigins: [String]?
    }

    mutating func decodeProfile(
        _ data: Data,
        expectedIdentifier: UUID?,
        recoverAuthority: Bool
    ) -> DecodedProfile? {
        let digest = SHA256.hash(data: data)
        if let cachedProfile,
           cachedProfile.profile.state.profileIdentifier == expectedIdentifier,
           cachedProfile.digest == digest {
            return DecodedProfile(profile: cachedProfile.profile, resetOrigins: nil)
        }
        cachedProfile = nil
        guard let state = try? PropertyListDecoder().decode(ProfileState.self, from: data),
              state.revocationCursor.sequence >= 0,
              state.authoritySequence >= 0,
              state.authoritySequence <= ExtensionRequestProfile.maximumRevision,
              state.reclaimedAuthorityRevision >= 0,
              state.reclaimedAuthorityRevision <= state.authoritySequence else { return nil }
        if let profile = validate(state, expectedIdentifier: expectedIdentifier) {
            cachedProfile = (digest, profile)
            return DecodedProfile(profile: profile, resetOrigins: nil)
        }
        guard recoverAuthority, !permissionsAreValid(state),
              let repaired = resetAuthority(state, expectedIdentifier: expectedIdentifier) else {
            return nil
        }
        let priorKeys = state.unreadableOriginKeys ?? Array(state.origins.keys.prefix(ExtensionRequestProfile.maximumOrigins))
        let dropped = priorKeys.filter {
            ExtensionRequestProfile.validPermissionKey($0) && repaired.state.origins[$0] == nil
        }
        return DecodedProfile(profile: repaired, resetOrigins: dropped.sorted() + repaired.state.origins.keys.sorted())
    }

    static func profileData(_ profile: ExtensionRequestProfile) -> Data? {
        guard let authorityData = try? encode(profile.state.origins),
              authorityData.count <= ExtensionRequestProfile.maximumAuthorityBytes,
              let data = try? encode(profile.state),
              data.count <= ExtensionRequestProfile.maximumProfileBytes else { return nil }
        return data
    }
}


struct ExtensionResponseEncoder: Sendable {
    static let maximumJournalRejectionBytes = 4 * 1024
    let messages: AuthorityMessages

    func ethereumReceiptData(_ receipt: ExtensionRequestStoreFiles.EthereumReceipt, id: Int, record: ExtensionRequestProfile.Record?) -> Data? {
        switch receipt {
        case .stored(let data): return data
        case .journal(let outcome): return ethereumJournalResponse(outcome, id: id)
        case .unknown(let useCheckpoint):
            guard let record else { return nil }
            return ethereumSubmissionUnknown(for: record, useCheckpoint: useCheckpoint)
        }
    }

    func ethereumSubmissionUnknown(for record: ExtensionRequestProfile.Record, useCheckpoint: Bool) -> Data? {
        if useCheckpoint, let stored = record.state.responseData,
           let json = ExtensionRequestProfileCodec.responseJSON(stored, id: record.id),
           let hash = ExtensionRequestProfileCodec.checkpointHash(in: json, allowResult: record.state.isActive) {
            return ethereumJournalResponse(.uncertain(hash), id: record.id)
        }
        return exactResponseData(.init(recoveredEthereumTransaction: record.id, payload: .error(.ethereumSubmissionUnknown(hash: nil)), approvalCommitted: false))
    }

    func ethereumJournalResponse(_ outcome: ExtensionRequestStoreFiles.EthereumNonceEvidence.Outcome, id: Int) -> Data? {
        let payload: ResponseToExtension.Payload
        switch outcome {
        case .reserved: return nil
        case .accepted(let hash): payload = .result(.string(hash))
        case .rejected(_, let response): return response
        case .uncertain(let hash):
            payload = .error(.ethereumSubmissionUnknown(hash: hash))
        }
        return exactResponseData(.init(recoveredEthereumTransaction: id, payload: payload))
    }

    func journalRejectionData(_ response: ResponseToExtension, responseData: Data) -> Data? {
        guard response.ethereumSubmissionRuledOut else { return nil }
        if responseData.count <= Self.maximumJournalRejectionBytes { return responseData }
        guard let fallback = response.usingOversizedErrorFallback, let data = exactResponseData(fallback),
              data.count <= Self.maximumJournalRejectionBytes else { return nil }
        return data
    }

    func interruptionResponseData(for request: SafariRequest?) -> Data? {
        guard let request else { return nil }
        return boundedResponseData(
            ResponseToExtension(for: request, payload: .error(.approvalInterrupted)),
            request: request
        )
    }

    func expirationResponseData(for request: SafariRequest) -> Data? {
        boundedResponseData(
            ResponseToExtension(for: request, payload: .error(.userRejected)),
            request: request
        )
    }

    func boundedResponseData(
        _ response: ResponseToExtension,
        request: SafariRequest,
        recoveryResponseData: Data? = nil
    ) -> Data? {
        if let data = exactResponseData(response) { return data }
        if let fallback = response.usingOversizedErrorFallback,
           let data = exactResponseData(fallback) { return data }
        if let recoveryResponseData { return recoveryResponseData }
        var fallback = ResponseToExtension(
            for: request,
            payload: .error(.internalError)
        )
        if response.approvalCommitted {
            fallback = fallback.markingApprovalCommitted()
        }
        return exactResponseData(fallback)
    }

    func exactResponseData(_ response: ResponseToExtension) -> Data? {
        if case .error(let error) = response.payload,
           case .literal(let message) = error.message,
           message.utf8.prefix(ExtensionBridge.maximumPayloadBytes + 1).count > ExtensionBridge.maximumPayloadBytes {
            return nil
        }
        guard let data = ExtensionBridge.payloadData(response.json(messages: messages), options: [.sortedKeys]),
              data.count <= ExtensionBridge.maximumPayloadBytes,
              ExtensionRequestProfileCodec.decodeResponseData(data, id: response.id) != nil else { return nil }
        return data
    }
}

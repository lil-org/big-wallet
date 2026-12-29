import Foundation
import WalletDomain

struct ExtensionRequestAdmission: Sendable {
    let store: ExtensionRequestFileStore

    enum AdmissionStep: Sendable {
        case completed(ExtensionBridge.EnqueueResult)
        case needsNetwork(SameChainAdmission)
    }

    struct SameChainAdmission: Sendable {
        fileprivate let store: ExtensionRequestFileStore
        fileprivate let ingress: ExtensionBridge.Ingress
        fileprivate let profileIdentifier: UUID?
        fileprivate let authority: RequestAuthoritySnapshot
        fileprivate let chainId: Int
    }

    struct ResolvedSameChainAdmission: Sendable {
        fileprivate let admission: SameChainAdmission
        fileprivate let network: ApprovalNetworkResolution
    }

    private enum AdmissionPhase {
        case prepare(transactionRejection: TransactionParsingError?)
        case resolved(ResolvedSameChainAdmission)
    }

    func beginAdmission(
        ingress: ExtensionBridge.Ingress,
        profileIdentifier: UUID?,
        transactionRejection: TransactionParsingError? = nil
    ) -> AdmissionStep {
        enqueue(ingress: ingress, profileIdentifier: profileIdentifier, phase: .prepare(transactionRejection: transactionRejection))
    }

    @concurrent
    func resolveAdmission(_ admission: SameChainAdmission) async -> ResolvedSameChainAdmission? {
        guard admission.store === store, !Task.isCancelled else { return nil }
        let network = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [ethereumNetworkResolver = store.ethereumNetworkResolver] in
                continuation.resume(returning: ethereumNetworkResolver(admission.chainId))
            }
        }
        guard !Task.isCancelled else { return nil }
        return ResolvedSameChainAdmission(admission: admission, network: network)
    }

    func completeAdmission(_ resolved: ResolvedSameChainAdmission) -> ExtensionBridge.EnqueueResult {
        let admission = resolved.admission
        guard admission.store === store else { return .rejected }
        guard case .completed(let result) = enqueue(
            ingress: admission.ingress, profileIdentifier: admission.profileIdentifier, phase: .resolved(resolved)
        ) else { return .unavailable }
        return result
    }

    private func enqueue(
        ingress: ExtensionBridge.Ingress,
        profileIdentifier: UUID?,
        phase: AdmissionPhase
    ) -> AdmissionStep {
        store.files.withLock(or: .completed(.unavailable)) {
            guard !Task.isCancelled else { return .completed(.unavailable) }
            let startedAt = store.sampleTime()
            guard ingress.responseOwner.isValid,
                  let ownerDigest = try? ingress.responseOwner.digest(configurationKey: ingress.request.configurationKey)
            else { return .completed(.rejected) }
            var profile: ExtensionRequestProfile
            switch store.recoverProfileLocked(profileIdentifier: profileIdentifier, startedAt: startedAt, authorize: { snapshot in
                guard let state = snapshot?.state else { return true }
                let attempt = ingress.request.enqueueAttempt
                guard !state.releasedAttempts.contains(where: {
                    $0.enqueueAttempt == attempt && !$0.expired(at: startedAt)
                }) else { return false }
                guard let existing = state.records.first(where: { $0.enqueueAttempt == attempt }) else { return true }
                return existing.responseOwnerDigest == ownerDigest
            }) {
            case .state(let recovered): profile = recovered
            case .missing: return .completed(.rejected)
            case .corrupt, .unavailable: return .completed(.unavailable)
            }

            if let index = profile.state.records.firstIndex(where: { $0.enqueueAttempt == ingress.request.enqueueAttempt }) {
                return replayLocked(ingress, ownerDigest: ownerDigest, in: &profile, at: index)
            }
            return admitLocked(ingress, ownerDigest: ownerDigest, phase: phase, in: &profile, now: startedAt.wall)
        }
    }

    private func replayLocked(
        _ ingress: ExtensionBridge.Ingress, ownerDigest: Data, in profile: inout ExtensionRequestProfile, at index: Int
    ) -> AdmissionStep {
        let existing = profile.state.records[index]
        guard existing.id == ingress.request.id,
              existing.configurationKey.utf8.elementsEqual(ingress.request.configurationKey.utf8),
              existing.responseOwnerDigest == ownerDigest,
              existing.requestFingerprint == ingress.fingerprint else {
            return .completed(.rejected)
        }
        guard !profile.deferredEthereumRequests.contains(existing.handle) else { return .completed(.unavailable) }
        let elapsed = store.continuousTime()
        let now = store.clock()
        let cutoff = ingress.approvalCutoff(at: now)
        let recoveryOnly = ingress.replayOnly || cutoff <= now ||
            existing.approvalDeadline(now: now, continuousTime: elapsed) <= now
        if recoveryOnly {
            guard store.expireApprovalLocked(in: &profile, at: index, now: now, elapsed: elapsed) else { return .completed(.unavailable) }
        } else if existing.state.isUncommitted, ingress.approvalWindow != nil,
                  profile.state.records[index].shortenApproval(to: cutoff, now: now, continuousTime: elapsed) {
            guard store.writeProfileLocked(profile, failureRecovery: .readBack) else { return .completed(.unavailable) }
        }
        guard store.files.synchronizeProfileLocked(existing.profileIdentifier) else { return .completed(.unavailable) }
        return .completed(.accepted(
            handle: existing.handle,
            approvalRequired: !recoveryOnly && existing.state.isActive,
            authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: existing.configurationKey),
            admissionKind: .replay,
            nativeDeliveryNonce: existing.nativeDeliveryNonce
        ))
    }

    private func deadlineFailure(
        for ingress: ExtensionBridge.Ingress, at now: Date, approvalCutoff: Date
    ) -> AdmissionStep? {
        guard approvalCutoff > now else { return .completed(.expired) }
        switch ExtensionBridge.admissionDeadlineDisposition(ingress.request.admissionDeadline, now: now) {
        case .admissible: return nil
        case .expired: return .completed(.expired)
        case .invalid: return .completed(.rejected)
        }
    }

    private func admitLocked(
        _ ingress: ExtensionBridge.Ingress, ownerDigest: Data, phase: AdmissionPhase,
        in profile: inout ExtensionRequestProfile, now: Date
    ) -> AdmissionStep {
        let profileIdentifier = profile.state.profileIdentifier
        let currentAuthority: RequestAuthoritySnapshot
        let nonceIssuanceGeneration: UInt64?
        if case .ethereum(let body) = ingress.request.body, body.method == .signTransaction {
            switch store.nonceJournal.admissionLocked(at: now, attempt: ingress.request.enqueueAttempt,
                    profileIdentifier: profileIdentifier, fingerprint: ingress.fingerprint, ownerDigest: ownerDigest) {
            case .rejected: return .completed(.rejected)
            case .submissionRejected: return .completed(.submissionRejected)
            case .submissionUnknown: return .completed(.submissionUnknown)
            case .unavailable: return .completed(.unavailable)
            case .available(let issuanceEpoch, let generation, let recoveryEpoch):
                let issued = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey,
                    ethereumNonceEpoch: issuanceEpoch)
                guard ingress.authority.ethereumNonceEpoch == issued.version.ethereumNonceEpoch else {
                    return .completed(.unauthorized(issued, staleNonceEpoch: ingress.authority.context == issued.version.context))
                }
                nonceIssuanceGeneration = generation
                currentAuthority = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey,
                    ethereumNonceEpoch: recoveryEpoch)
            }
        } else {
            nonceIssuanceGeneration = nil
            currentAuthority = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)
        }
        guard !ingress.replayOnly else { return .completed(.rejected) }
        if let failure = deadlineFailure(for: ingress, at: now, approvalCutoff: ingress.approvalCutoff(at: now)) {
            return failure
        }
        guard store.persistProfileIdentityIfMissing(profile) else { return .completed(.unavailable) }
        guard ExtensionRequestProfile.authorityMatches(ingress.authority, current: currentAuthority.version,
                                                       provider: ingress.request.provider, requestName: ingress.request.name),
              ExtensionRequestProfile.requestIsAuthorized(ingress.request, by: currentAuthority) else {
            return .completed(.unauthorized(ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)))
        }
        if case .prepare(let rejection?) = phase { return .completed(.invalidTransaction(rejection)) }
        if case .resolved(let resolved) = phase {
            let admission = resolved.admission
            guard ExtensionRequestProfile.authorityMatches(
                admission.authority.version, current: currentAuthority.version, provider: .ethereum
            ), admission.authority.ethereumAccount == currentAuthority.ethereumAccount,
               admission.authority.ethereumChainId == currentAuthority.ethereumChainId else {
                return .completed(.unauthorized(ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)))
            }
        }
        guard ExtensionRequestProfile.pinOrigin(in: &profile.state, configurationKey: ingress.request.configurationKey, now: now) else {
            return .completed(.originCapacityReached)
        }
        if let result = queueDecisionLocked(for: ingress.request, ownerDigest: ownerDigest, in: profile) {
            return result
        }

        guard let boundRequest = ExtensionRequestProfileCodec.bind(ingress, authority: currentAuthority) else {
            return .completed(.rejected)
        }
        let sameChainTarget = EthereumDappRequestProcessor.sameChainSwitchTarget(for: boundRequest.request)
        if case .prepare = phase, let chainId = sameChainTarget {
            return .needsNetwork(SameChainAdmission(store: store, ingress: ingress, profileIdentifier: profileIdentifier,
                authority: currentAuthority, chainId: chainId))
        }
        if case .resolved(let resolved) = phase {
            guard sameChainTarget == resolved.admission.chainId else { return .completed(.rejected) }
            if case .unavailable = resolved.network { return .completed(.unavailable) }
        }
        return publishLocked(ingress, ownerDigest: ownerDigest, phase: phase, in: &profile,
                             boundRequest: boundRequest, authority: currentAuthority.version,
                             nonceIssuanceGeneration: nonceIssuanceGeneration)
    }

    private func queueDecisionLocked(
        for request: SafariRequest, ownerDigest: Data, in profile: ExtensionRequestProfile
    ) -> AdmissionStep? {
        if request.name == "switchAccount", request.provider == .unknown {
            let switches = profile.state.records.lazy.filter(profile.isOutstandingManualSwitch)
            if let existing = switches.last(where: {
                $0.configurationKey == request.configurationKey && $0.responseOwnerDigest == ownerDigest
            }) {
                guard store.files.synchronizeProfileLocked(existing.profileIdentifier) else { return .completed(.unavailable) }
                return .completed(.accepted(
                    handle: existing.handle,
                    approvalRequired: existing.state.isActive,
                    authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: existing.configurationKey),
                    admissionKind: .coalesced,
                    nativeDeliveryNonce: existing.nativeDeliveryNonce
                ))
            }
            if switches.count >= ExtensionBridge.maximumRequests {
                return .completed(.manualSwitchCapacityReached)
            }
        }

        var active = 0
        var atOrigin = 0
        for record in profile.state.records where record.state.isActive {
            active += 1
            if record.configurationKey == request.configurationKey { atOrigin += 1 }
            if active >= ExtensionBridge.maximumRequests || atOrigin >= ExtensionBridge.maximumRequestsPerHost {
                return .completed(.rejected)
            }
        }
        return nil
    }

    private func publishLocked(
        _ ingress: ExtensionBridge.Ingress, ownerDigest: Data, phase: AdmissionPhase,
        in profile: inout ExtensionRequestProfile,
        boundRequest: (request: SafariRequest, payload: ExtensionRequestProfile.ActiveRequestPayload),
        authority: RequestAuthorityVersion, nonceIssuanceGeneration: UInt64?
    ) -> AdmissionStep {
        let profileIdentifier = profile.state.profileIdentifier
        guard let requestToken = uniqueToken(in: profile.state),
              let nativeDeliveryNonceValue = uniqueToken(in: profile.state, excluding: requestToken) else {
            return .completed(.rejected)
        }
        let immediateResponseData: Data?
        if case .resolved(let resolved) = phase,
           let response = EthereumDappRequestProcessor.sameChainSwitchResponse(
            for: boundRequest.request, network: resolved.network
           ) {
            guard let data = store.responses.boundedResponseData(response, request: boundRequest.request) else {
                return .completed(.unavailable)
            }
            immediateResponseData = data
        } else {
            immediateResponseData = nil
        }

        let admissionContinuousTime = store.continuousTime()
        let admissionNow = store.clock()
        let approvalCutoff = ingress.approvalCutoff(at: admissionNow)
        if let failure = deadlineFailure(for: ingress, at: admissionNow, approvalCutoff: approvalCutoff) {
            return failure
        }
        guard admissionContinuousTime.isFinite, admissionContinuousTime >= 0 else { return .completed(.unavailable) }
        var record = ExtensionRequestProfile.Record(
            id: ingress.request.id,
            profileIdentifier: profileIdentifier,
            enqueueAttempt: ingress.request.enqueueAttempt,
            requestToken: requestToken,
            responseOwnerDigest: ownerDigest,
            purpose: .init(provider: ingress.request.provider, name: ingress.request.name),
            configurationKey: ingress.request.configurationKey,
            requestFingerprint: ingress.fingerprint,
            authority: authority,
            nonceIssuanceGeneration: nonceIssuanceGeneration,
            admissionCreatedAt: admissionNow,
            admissionContinuousTime: admissionContinuousTime,
            approvalCutoff: approvalCutoff,
            approvalLifetime: approvalCutoff.timeIntervalSince(admissionNow),
            createdAt: admissionNow,
            state: .pending(request: boundRequest.payload, approval: .unowned),
            nativeDeliveryNonce: .init(value: nativeDeliveryNonceValue)
        )
        if let immediateResponseData {
            record.complete(response: immediateResponseData, at: admissionNow)
        }
        guard !Task.isCancelled else { return .completed(.unavailable) }
        guard let retiredHandles = profile.admit(record) else { return .completed(.rejected) }
        guard let data = ExtensionRequestProfileCodec.profileData(profile) else {
            return .completed(.unavailable)
        }
        let publicationTime = store.clock()
        guard approvalCutoff > publicationTime else { return .completed(.expired) }
        if let failure = deadlineFailure(for: ingress, at: publicationTime, approvalCutoff: ingress.approvalCutoff(at: publicationTime)) {
            return failure
        }
        guard !Task.isCancelled else { return .completed(.unavailable) }
        guard store.publishProfileLocked(
            data, profileIdentifier: profileIdentifier, failureRecovery: .readBack
        ) else {
            return .completed(.unavailable)
        }
        for handle in retiredHandles { store.files.removeOperationLockLocked(handle: handle) }
        return .completed(.accepted(
            handle: record.handle,
            approvalRequired: record.state.isActive,
            authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: record.configurationKey),
            admissionKind: .new,
            nativeDeliveryNonce: record.nativeDeliveryNonce
        ))
    }

    private func uniqueToken(
        in profile: ExtensionRequestProfile.State,
        excluding excluded: UUID? = nil
    ) -> UUID? {
        for _ in 0..<16 {
            let candidate = store.token()
            if candidate != excluded,
               !profile.releasedAttempts.contains(where: { $0.requestToken == candidate }),
               !profile.records.contains(where: {
                   $0.requestToken == candidate ||
                    $0.nativeDeliveryNonce.value == candidate
               }) {
                return candidate
            }
        }
        return nil
    }
}

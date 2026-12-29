import Foundation
import WalletDomain

struct ExtensionResponseDelivery: Sendable {
    let store: ExtensionRequestFileStore

    private struct Target {
        let handle: RequestHandle
        let configurationKey: String
        let access: NativeRequestContext.ResponseAccess

        func authorizes(_ record: ExtensionRequestProfile.Record) -> Bool {
            record.handle == handle && record.configurationKey == configurationKey && access.authorizes(record)
        }

        func record(in profile: ExtensionRequestProfile) -> ExtensionRequestProfile.Record? {
            profile.state.records.first(where: authorizes)
        }
    }

    func responseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseStatusResult {
        let profile: ExtensionRequestProfile
        switch store.observeProfile(
            profileIdentifier: handle.profileIdentifier
        ) {
        case .state(let loaded): profile = loaded
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
        let target = Target(handle: handle, configurationKey: configurationKey, access: access)
        guard let record = target.record(in: profile) else { return .missing }
        if case .completed = record.state { return .ready }
        if case .document = access, record.nonceIssuanceGeneration != nil { return .ethereumTransfer }
        return .pending
    }

    func authorizeResponseAccess(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseAccessResult {
        store.files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            switch store.observeProfileLocked(profileIdentifier: handle.profileIdentifier, recoverAuthority: true) {
            case .state(let profile):
                return target.record(in: profile) == nil ? .missing : .authorized
            case .missing: return .missing
            case .corrupt, .unavailable: return .unavailable
            }
        }
    }

    func pollResponse(
        handle: RequestHandle, configurationKey: String, maintenance: ResponseMaintenance,
        document: NativeRequestContext.DocumentIdentity
    ) -> ExtensionBridge.ResponseReadResult {
        guard document.isValid, ExtensionRequestProfile.validConfigurationKey(configurationKey) else { return .missing }
        let target = Target(handle: handle, configurationKey: configurationKey, access: .document(document))
        var checksJournal = false
        let result: ExtensionBridge.ResponseReadResult = store.files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            guard !Task.isCancelled else { return .unavailable }
            let identifier = handle.profileIdentifier
            let startedAt = store.sampleTime()
            let current = store.observeProfileLocked(profileIdentifier: identifier, recoverAuthority: maintenance != .none) { decoded in
                guard let record = target.record(in: decoded.profile) else { return .missing }
                guard !Task.isCancelled else { return .unavailable }
                checksJournal = record.nonceIssuanceGeneration != nil
                if maintenance == .none, record.state.request != nil { return .state(decoded.profile) }
                return store.recoverDecodedProfileLocked(decoded, handle: handle, startedAt: startedAt,
                                                         maintaining: maintenance == .interactive)
            }
            switch current {
            case .missing: return .missing
            case .corrupt, .unavailable: return .unavailable
            case .state(var profile):
                guard !Task.isCancelled else { return .unavailable }
                if maintenance == .expire,
                   let index = profile.state.records.firstIndex(where: { $0.handle == handle }),
                   !store.expireApprovalLocked(in: &profile, at: index, now: store.clock(), elapsed: store.continuousTime()) {
                    return .unavailable
                }
                let stored = storedResponseLocked(in: profile, for: target)
                return delivery(from: stored, id: handle.id, configurationKey: configurationKey)
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        switch result {
        case .expired: return .missing
        case .missing, .unavailable: break
        case .pending where checksJournal: break
        case .pending, .response, .journalReceipt: return result
        }
        let fallback = recoverMissingEthereumResponse(handle: handle, configurationKey: configurationKey, access: target.access)
        switch (result, fallback) {
        case (_, .expired): return .missing
        case (.unavailable, .pending), (.unavailable, .missing): return .unavailable
        default: return fallback
        }
    }

    func prepareResponseDelivery(
        handle: RequestHandle,
        configurationKey: String,
        document: NativeRequestContext.DocumentIdentity
    ) -> ExtensionBridge.ResponseReadResult {
        store.files.withLock(or: .unavailable) {
            prepareResponseDeliveryLocked(handle: handle, configurationKey: configurationKey, document: document)
        }
    }

    private func recoverResponseProfileLocked(
        for target: Target,
        manualOnly: Bool = false
    ) -> ExtensionRequestFileStore.ProfileRead {
        store.recoverProfileLocked(profileIdentifier: target.handle.profileIdentifier, authorize: { snapshot in
            guard let snapshot, let record = target.record(in: snapshot) else { return false }
            return !manualOnly || record.purpose == .manualSwitch
        }).accessing(target.handle)
    }

    private enum StoredResponse {
        case ready(ExtensionRequestProfile.State, ExtensionRequestProfile.Record.Purpose, Data)
        case pending, expired, missing, unavailable
    }

    private func storedResponseLocked(for target: Target, manualOnly: Bool = false) -> StoredResponse {
        let profile: ExtensionRequestProfile
        switch recoverResponseProfileLocked(for: target, manualOnly: manualOnly) {
        case .state(let current): profile = current
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
        return storedResponseLocked(in: profile, for: target)
    }

    private func storedResponseLocked(in profile: ExtensionRequestProfile, for target: Target) -> StoredResponse {
        let handle = target.handle
        guard let record = target.record(in: profile) else { return .missing }
        guard case .completed(_, let stored, _) = record.state else { return .pending }
        if var retention = record.recoveredReceipt {
            guard let expired = try? store.nonceJournal.recoveredReceiptExpiredLocked(&retention, record: record, now: store.clock()) else { return .unavailable }
            if expired { return .missing }
        } else if profile.expiredResponses.contains(handle) {
            // A missing profile reply lets the poller check the journal's longer receipt window.
            return record.nonceIssuanceGeneration == nil ? .expired : .missing
        }
        guard store.files.synchronizeProfileLocked(handle.profileIdentifier) else { return .unavailable }
        return .ready(profile.state, record.purpose, stored)
    }

    func confirmResponseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseStatusResult {
        store.files.withLock(or: .unavailable) {
            let manualOnly: Bool
            switch access {
            case .document: manualOnly = true
            case .worker, .popup: manualOnly = false
            }
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            switch storedResponseLocked(for: target, manualOnly: manualOnly) {
            case .ready(_, let purpose, let stored):
                guard purpose == .networkAddition else { return .ready }
                guard let response = ExtensionRequestProfileCodec.decodeResponseData(stored, id: handle.id) else { return .unavailable }
                return response.addsEthereumChain ? .readyWithNetworkChange : .ready
            case .pending: return .pending
            case .expired, .missing: return .missing
            case .unavailable: return .unavailable
            }
        }
    }

    private func prepareResponseDeliveryLocked(handle: RequestHandle, configurationKey: String,
                                              document: NativeRequestContext.DocumentIdentity) -> ExtensionBridge.ResponseReadResult {
        let target = Target(handle: handle, configurationKey: configurationKey, access: .document(document))
        return delivery(from: storedResponseLocked(for: target), id: handle.id, configurationKey: configurationKey)
    }

    private func delivery(from storedResponse: StoredResponse, id: Int, configurationKey: String) -> ExtensionBridge.ResponseReadResult {
        switch storedResponse {
        case .ready(let profile, _, let stored):
            guard let response = ExtensionRequestProfileCodec.responseJSON(stored, id: id),
                  let delivery = WireProtocol.JSONObject(["id": id, "response": response,
                      "state": ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: configurationKey).json])
            else { return .unavailable }
            return .response(delivery)
        case .pending: return .pending
        case .expired: return .expired
        case .missing: return .missing
        case .unavailable: return .unavailable
        }
    }

    func recoverMissingEthereumResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) -> ExtensionBridge.ResponseReadResult {
        guard case .document(let document) = access, document.isValid,
              ExtensionRequestProfile.validConfigurationKey(configurationKey),
              let digest = try? NativeRequestContext.ResponseOwner.document(document).digest(configurationKey: configurationKey)
        else { return .missing }
        let target = Target(handle: handle, configurationKey: configurationKey, access: access)
        func recoverLocked(_ observed: ExtensionRequestFileStore.ProfileRead) -> ExtensionBridge.ResponseReadResult {
            let canRecoverProfile: Bool
            var matching: ExtensionRequestProfile.Record?
            switch observed {
            case .state(let profile):
                if let record = profile.state.records.first(where: { $0.handle == handle }) {
                    guard target.authorizes(record) else { return .missing }
                    guard record.nonceIssuanceGeneration != nil else { return .pending }
                    if var retention = record.recoveredReceipt {
                        guard let expired = try? store.nonceJournal.recoveredReceiptExpiredLocked(&retention, record: record, now: store.clock()) else { return .unavailable }
                        if expired { return .expired }
                    }
                    matching = record
                }
                canRecoverProfile = matching == nil
            case .missing: canRecoverProfile = true
            case .corrupt, .unavailable: canRecoverProfile = false
            }
            guard let decision = try? store.nonceJournal.responseLocked(handle: handle, ownerDigest: digest, matching: matching) else { return .unavailable }
            let receipt: EthereumNonceJournal.Receipt
            switch decision {
            case .missing where matching == nil:
                return canRecoverProfile ? .missing : .unavailable
            case .missing, .pending, .deferred, .checkpoint(_, _, .pending):
                return matching?.storedResponseExpired(at: store.sampleTime()) == true ? .expired : .pending
            case .checkpoint(_, _, .unavailable), .releasedBroadcast: return .unavailable
            case .undispatched(let hash):
                guard let matching, let stored = store.nonceJournal.persistNotSubmittedLocked(transactionHash: hash, record: matching) else { return .unavailable }
                receipt = .stored(stored)
            case .checkpoint(_, let outcome, .ready): receipt = .journal(outcome)
            case .expired: return .expired
            case .terminal(let verified, _):
                if case .stored = verified {
                    let delivery = prepareResponseDeliveryLocked(handle: handle, configurationKey: configurationKey, document: document)
                    if case .response = delivery { return delivery }
                }
                receipt = verified
            }
            guard let data = store.responses.ethereumReceiptData(receipt, id: handle.id, record: matching),
                  let response = ExtensionRequestProfileCodec.responseJSON(data, id: handle.id) else { return .unavailable }
            if canRecoverProfile, case .state(let profile) = store.recoverProfileLocked(profileIdentifier: handle.profileIdentifier),
               store.persistProfileIdentityIfMissing(profile),
               let delivery = WireProtocol.JSONObject(["id": handle.id, "response": response,
                   "state": ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey).json]) {
                return .response(delivery)
            }
            guard let terminal = WireProtocol.JSONObject(response) else { return .unavailable }
            return .journalReceipt(terminal)
        }
        return store.files.withExistingStoreLock(unavailable: .unavailable, missing: .missing, withoutProfileDirectory: { status in
            recoverLocked(status == .missing ? .missing : .unavailable)
        }) {
            recoverLocked(store.observeProfileLocked(profileIdentifier: handle.profileIdentifier))
        }
    }

    func acknowledgeResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.StoreMutationResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            var profile: ExtensionRequestProfile
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            switch recoverResponseProfileLocked(for: target) {
            case .state(let current): profile = current
            case .missing: return .ownershipLost
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            guard let index = profile.state.records.firstIndex(where: target.authorizes) else { return .ownershipLost }
            switch profile.state.records[index].acknowledgeResponse() {
            case .notCompleted: return .retryablePersistenceFailure
            case .alreadyRecorded: return store.synchronizedMutationResultLocked(handle.profileIdentifier)
            case .recorded: break
            }
            return store.writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    func releaseResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.StoreMutationResult {
        guard case .document(let document) = access, document.isValid,
              ExtensionRequestProfile.validConfigurationKey(configurationKey),
              let digest = try? NativeRequestContext.ResponseOwner.document(document).digest(configurationKey: configurationKey)
        else { return .ownershipLost }
        return store.files.withLock(or: .retryablePersistenceFailure) {
            var profile: ExtensionRequestProfile
            switch store.observeProfileLocked(profileIdentifier: handle.profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return .ownershipLost
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            let now = store.sampleTime()
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                guard profile.state.releasedAttempts.contains(where: {
                    $0.id == handle.id && $0.requestToken == handle.token.value && $0.ownerDigest == digest &&
                        !$0.expired(at: now)
                }) else { return .ownershipLost }
                return store.synchronizedMutationResultLocked(handle.profileIdentifier)
            }
            let record = profile.state.records[index]
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            guard target.authorizes(record),
                  record.nonceIssuanceGeneration == nil, record.pendingEthereumSettlement == nil,
                  record.recoveredReceipt == nil, case .completed = record.state,
                  record.purpose == .ordinary || record.purpose == .networkAddition
            else { return .ownershipLost }
            guard store.files.removeOperationLockLocked(handle: handle) else { return .retryablePersistenceFailure }
            profile.releaseResponse(at: index, ownerDigest: digest, now: now)
            guard store.writeProfileLocked(profile, failureRecovery: .readBack) else { return .retryablePersistenceFailure }
            return .persisted
        }
    }
}

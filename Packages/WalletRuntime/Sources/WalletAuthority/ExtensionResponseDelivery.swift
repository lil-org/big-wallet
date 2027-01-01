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
        store.withExistingStoreLock(unavailable: .unavailable, missing: .missing) { storage in
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            switch storage.observeProfile(profileIdentifier: handle.profileIdentifier, recoverAuthority: true) {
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
        let result: ExtensionBridge.ResponseReadResult = store.withExistingStoreLock(unavailable: .unavailable, missing: .missing) { storage in
            guard !Task.isCancelled else { return .unavailable }
            let current = storage.profileForPoll(handle: handle, maintenance: maintenance, matching: target.record(in:))
            checksJournal = current.checksJournal
            switch current.read {
            case .missing: return .missing
            case .corrupt, .unavailable: return .unavailable
            case .state(var profile):
                guard !Task.isCancelled else { return .unavailable }
                if maintenance == .expire,
                   let index = profile.state.records.firstIndex(where: { $0.handle == handle }),
                   !storage.expireApproval(in: &profile, at: index, now: store.clock(), elapsed: store.continuousTime()) {
                    return .unavailable
                }
                let stored = storedResponse(storage, in: profile, for: target)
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
        store.withLock(or: .unavailable) { storage in
            let target = Target(handle: handle, configurationKey: configurationKey, access: .document(document))
            return prepareResponseDelivery(storage, for: target)
        }
    }

    private func recoverResponseProfile(
        _ storage: borrowing LockedRequestStorage,
        for target: Target,
        manualOnly: Bool = false
    ) -> ExtensionRequestFileStore.ProfileRead {
        storage.recoverProfile(profileIdentifier: target.handle.profileIdentifier, authorize: { snapshot in
            guard let snapshot, let record = target.record(in: snapshot) else { return false }
            return !manualOnly || record.purpose == .manualSwitch
        }).accessing(target.handle)
    }

    private enum StoredResponse {
        case ready(ExtensionRequestProfile.State, ExtensionRequestProfile.Record.Purpose, Data)
        case pending, expired, missing, unavailable

        func status(id: Int) -> ExtensionBridge.ResponseStatusResult {
            switch self {
            case .ready(_, let purpose, let stored):
                guard purpose == .networkAddition else { return .ready }
                guard let response = ExtensionRequestProfileCodec.decodeResponseData(stored, id: id) else { return .unavailable }
                return response.addsEthereumChain ? .readyWithNetworkChange : .ready
            case .pending: return .pending
            case .expired, .missing: return .missing
            case .unavailable: return .unavailable
            }
        }
    }

    private func storedResponse(
        _ storage: borrowing LockedRequestStorage, for target: Target, manualOnly: Bool = false
    ) -> StoredResponse {
        let profile: ExtensionRequestProfile
        switch recoverResponseProfile(storage, for: target, manualOnly: manualOnly) {
        case .state(let current): profile = current
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
        return storedResponse(storage, in: profile, for: target)
    }

    private func storedResponse(
        _ storage: borrowing LockedRequestStorage, in profile: ExtensionRequestProfile, for target: Target
    ) -> StoredResponse {
        guard let record = target.record(in: profile) else { return .missing }
        let response = checkedResponse(storage, in: profile, record: record)
        if case .ready = response, !storage.synchronizeProfile(target.handle.profileIdentifier) { return .unavailable }
        return response
    }

    private func checkedResponse(
        _ storage: borrowing LockedRequestStorage, in profile: ExtensionRequestProfile, record: ExtensionRequestProfile.Record
    ) -> StoredResponse {
        guard !profile.deferredEthereumRequests.contains(record.handle) else { return .unavailable }
        guard case .completed(let completion) = record.state else { return .pending }
        if var retention = completion.recoveredReceipt {
            guard let expired = try? storage.recoveredReceiptExpired(&retention, record: record, now: store.clock()) else { return .unavailable }
            if expired { return .missing }
        } else if profile.expiredResponses.contains(record.handle) {
            // A missing profile reply lets the poller check the journal's longer receipt window.
            return record.nonceIssuanceGeneration == nil ? .expired : .missing
        }
        return .ready(profile.state, record.purpose, completion.response)
    }

    func confirmResponseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseStatusResult {
        store.withLock(or: .unavailable) { storage in
            let manualOnly: Bool
            switch access {
            case .document: manualOnly = true
            case .worker, .popup: manualOnly = false
            }
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            return storedResponse(storage, for: target, manualOnly: manualOnly).status(id: handle.id)
        }
    }

    func applyCompletedResponses(
        _ items: [InternalSafariRequest.CompletionIdentity], profileIdentifier: UUID?
    ) -> [ExtensionBridge.CompletionResult]? {
        guard !items.isEmpty, items.count <= ExtensionBridge.maximumRetainedRequests else { return nil }
        var offsets = [UUID: Int]()
        for (offset, item) in items.enumerated() {
            guard offsets.updateValue(offset, forKey: item.token.value) == nil else { return nil }
        }
        func match(_ record: ExtensionRequestProfile.Record) -> Int? {
            guard let offset = offsets[record.requestToken] else { return nil }
            let item = items[offset]
            let handle = RequestHandle(id: item.id, token: item.token, profileIdentifier: profileIdentifier)
            let target = Target(handle: handle, configurationKey: item.configurationKey, access: .popup)
            return target.authorizes(record) ? offset : nil
        }
        return store.withLock(or: nil) { storage in
            var profile: ExtensionRequestProfile
            let read = storage.recoverProfile(profileIdentifier: profileIdentifier) { snapshot in
                guard let snapshot else { return false }
                return snapshot.state.records.contains { match($0) != nil }
            }
            switch read {
            case .state(let current): profile = current
            case .missing: return Array(repeating: .missing, count: items.count)
            case .corrupt, .unavailable: return nil
            }
            var changed = false
            var replayed = false
            var results = Array(repeating: ExtensionBridge.CompletionResult.missing, count: items.count)
            for index in profile.state.records.indices {
                let record = profile.state.records[index]
                guard let offset = match(record) else { continue }
                let status = checkedResponse(storage, in: profile, record: record).status(id: record.id)
                switch status {
                case .ready, .readyWithNetworkChange:
                    switch profile.state.records[index].acknowledgeResponse() {
                    case .recorded: changed = true
                    case .alreadyRecorded: replayed = true
                    case .notCompleted: return nil
                    }
                    results[offset] = status == .readyWithNetworkChange ? .appliedWithNetworkChange : .applied
                case .pending, .ethereumTransfer: results[offset] = .pending
                case .missing: break
                case .unavailable: results[offset] = .unavailable
                }
            }
            if changed {
                guard storage.writeProfile(profile) else { return nil }
            } else if replayed {
                guard storage.synchronizeProfile(profileIdentifier) else { return nil }
            }
            return results
        }
    }

    private func prepareResponseDelivery(
        _ storage: borrowing LockedRequestStorage, for target: Target
    ) -> ExtensionBridge.ResponseReadResult {
        delivery(from: storedResponse(storage, for: target), id: target.handle.id, configurationKey: target.configurationKey)
    }

    private func delivery(from storedResponse: StoredResponse, id: Int, configurationKey: String) -> ExtensionBridge.ResponseReadResult {
        switch storedResponse {
        case .ready(let profile, _, let stored):
            guard let terminal = ExtensionRequestProfileCodec.validatedResponse(stored, id: id) else { return .unavailable }
            return .response(.init(response: terminal.wire.object,
                state: ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: configurationKey),
                addsEthereumChain: terminal.response.addsEthereumChain))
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
        func recover(
            _ storage: borrowing LockedRequestStorage, from observed: ExtensionRequestFileStore.ProfileRead
        ) -> ExtensionBridge.ResponseReadResult {
            let canRecoverProfile: Bool
            var matching: ExtensionRequestProfile.Record?
            switch observed {
            case .state(let profile):
                if let record = profile.state.records.first(where: { $0.handle == handle }) {
                    guard target.authorizes(record) else { return .missing }
                    guard record.nonceIssuanceGeneration != nil else { return .pending }
                    if var retention = record.recoveredReceipt {
                        guard let expired = try? storage.recoveredReceiptExpired(&retention, record: record, now: store.clock()) else { return .unavailable }
                        if expired { return .expired }
                    }
                    matching = record
                }
                canRecoverProfile = matching == nil
            case .missing: canRecoverProfile = true
            case .corrupt, .unavailable: canRecoverProfile = false
            }
            guard let decision = try? storage.ethereumResponse(handle: handle, ownerDigest: digest, matching: matching) else { return .unavailable }
            let receipt: EthereumNonceJournal.Receipt
            switch decision {
            case .missing where matching == nil:
                return canRecoverProfile ? .missing : .unavailable
            case .missing, .pending, .deferred, .checkpoint(_, _, .pending):
                return matching?.storedResponseExpired(at: store.sampleTime()) == true ? .expired : .pending
            case .checkpoint(_, _, .unavailable), .releasedBroadcast: return .unavailable
            case .undispatched(let hash):
                guard let matching, let stored = storage.persistNotSubmitted(transactionHash: hash, record: matching) else { return .unavailable }
                receipt = .stored(stored)
            case .checkpoint(_, let outcome, .ready): receipt = .journal(outcome)
            case .expired: return .expired
            case .terminal(let verified, _):
                if case .stored = verified {
                    let delivery = prepareResponseDelivery(storage, for: target)
                    if case .response = delivery { return delivery }
                }
                receipt = verified
            }
            guard let data = store.responses.ethereumReceiptData(receipt, id: handle.id, record: matching),
                  let terminal = ExtensionRequestProfileCodec.validatedResponse(data, id: handle.id) else { return .unavailable }
            if canRecoverProfile, case .state(let profile) = storage.recoverProfile(profileIdentifier: handle.profileIdentifier),
               storage.persistProfileIdentityIfMissing(profile) {
                return .response(.init(response: terminal.wire.object,
                    state: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey),
                    addsEthereumChain: terminal.response.addsEthereumChain))
            }
            return .journalReceipt(terminal.wire.object)
        }
        return store.withExistingStoreLock(unavailable: .unavailable, missing: .missing, withoutProfileDirectory: { storage, status in
            recover(storage, from: status == .missing ? .missing : .unavailable)
        }) { storage in
            recover(storage, from: storage.observeProfile(profileIdentifier: handle.profileIdentifier))
        }
    }

    func acknowledgeResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.StoreMutationResult {
        store.withLock(or: .retryablePersistenceFailure) { storage in
            var profile: ExtensionRequestProfile
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            switch recoverResponseProfile(storage, for: target) {
            case .state(let current): profile = current
            case .missing: return .ownershipLost
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            guard let index = profile.state.records.firstIndex(where: target.authorizes) else { return .ownershipLost }
            switch profile.state.records[index].acknowledgeResponse() {
            case .notCompleted: return .retryablePersistenceFailure
            case .alreadyRecorded: return storage.synchronizedMutationResult(handle.profileIdentifier)
            case .recorded: break
            }
            return storage.persistMutation(profile)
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
        return store.withLock(or: .retryablePersistenceFailure) { storage in
            var profile: ExtensionRequestProfile
            switch storage.observeProfile(profileIdentifier: handle.profileIdentifier) {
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
                return storage.synchronizedMutationResult(handle.profileIdentifier)
            }
            let record = profile.state.records[index]
            let target = Target(handle: handle, configurationKey: configurationKey, access: access)
            guard target.authorizes(record),
                  record.nonceIssuanceGeneration == nil, record.pendingEthereumSettlement == nil,
                  record.recoveredReceipt == nil, case .completed = record.state,
                  record.purpose == .ordinary || record.purpose == .networkAddition
            else { return .ownershipLost }
            guard storage.removeOperationLock(handle: handle) else { return .retryablePersistenceFailure }
            profile.releaseResponse(at: index, ownerDigest: digest, now: now)
            return storage.persistMutation(profile)
        }
    }
}

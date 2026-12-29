import Foundation
import WalletDomain

extension ExtensionRequestExecution {
    func recordNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        owner: NativeDeliveryOwner
    ) -> ExtensionBridge.StoreMutationResult {
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: nativeDeliveryNonce,
            owner: owner
        )
        return updateReceipt(handle: handle) { $0.recordDeliveryReceipt(receipt) }
    }

    func clearNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.StoreMutationResult {
        updateReceipt(handle: handle) {
            $0.clearDeliveryReceipt(nonce: nativeDeliveryNonce, runtimeInstanceIdentifier: runtimeInstanceIdentifier)
        }
    }

    private func updateReceipt(
        handle: RequestHandle,
        change: (inout ExtensionRequestProfile.Record) -> ExtensionRequestProfile.Record.DeliveryChange
    ) -> ExtensionBridge.StoreMutationResult {
        store.withRecoveredRecord(handle, missing: .ownershipLost, unavailable: .retryablePersistenceFailure) { profile, index in
            switch change(&profile.state.records[index]) {
            case .ownershipLost: return .ownershipLost
            case .unchanged: return store.synchronizedMutationResultLocked(handle.profileIdentifier)
            case .changed:
                return store.writeProfileLocked(profile, failureRecovery: .readBack) ? .persisted : .retryablePersistenceFailure
            }
        }
    }

    func interruptNativeApproval(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.NativeInterruptionResult {
        store.files.withLock(or: .retryablePersistenceFailure) {
            func ownsReceipt(_ record: ExtensionRequestProfile.Record) -> Bool {
                record.handle == handle && record.nativeDeliveryReceipt?.matches(
                    nativeDeliveryNonce: nativeDeliveryNonce,
                    runtimeInstanceIdentifier: runtimeInstanceIdentifier
                ) == true
            }
            guard case .state(var profile) = store.reconcileProfileAuthorityLocked(
                handle: handle,
                interrupting: ownsReceipt
            ) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .ownershipLost
            }
            if case .completed(_, let response, _) = profile.state.records[index].state {
                guard store.files.synchronizeProfileLocked(handle.profileIdentifier) else {
                    return .retryablePersistenceFailure
                }
                if let terminal = ExtensionRequestProfileCodec.decodeResponseData(response, id: handle.id),
                   case .error(let error) = terminal.payload,
                   error == ProviderResponseError.approvalInterrupted.rendered(using: store.responses.messages) {
                    return .interrupted
                }
                return .responseReady
            }
            guard ownsReceipt(profile.state.records[index]) else { return .ownershipLost }
            let hasBroadcastCheckpoint: Bool
            let record = profile.state.records[index]
            if case .broadcastPrepared = record.state {
                hasBroadcastCheckpoint = true
                if store.files.operationLockStatusLocked(handle: handle) == .unlocked {
                    store.nonceJournal.observeReleasedOwnerLocked(profile.state.records[index])
                }
            } else {
                hasBroadcastCheckpoint = false
            }
            guard profile.interruptNativeRecord(at: index, now: store.clock(), responses: store.responses),
                  store.writeProfileLocked(profile, failureRecovery: .readBack) else {
                return .retryablePersistenceFailure
            }
            if case .broadcastPrepared(let claimID, let request, let stored, _) = record.state, request.provider == .ethereum,
               let json = ExtensionRequestProfileCodec.responseJSON(stored, id: handle.id),
               let hash = ExtensionRequestProfileCodec.checkpointHash(in: json),
               store.responses.ethereumJournalResponse(.uncertain(hash), id: handle.id) == stored {
                store.nonceJournal.recordPublishedUnknownLocked(hash: hash, data: stored, record: record, claimID: claimID)
            }
            store.files.removeOperationLockLocked(handle: handle)

            return hasBroadcastCheckpoint ? .responseReady : .interrupted
        }
    }
}

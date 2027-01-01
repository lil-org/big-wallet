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
        store.withRecoveredRecord(handle, missing: .ownershipLost, unavailable: .retryablePersistenceFailure) { storage, profile, index in
            switch change(&profile.state.records[index]) {
            case .ownershipLost: return .ownershipLost
            case .unchanged: return storage.synchronizedMutationResult(handle.profileIdentifier)
            case .changed: return storage.persistMutation(profile)
            }
        }
    }

    func interruptNativeApproval(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.NativeInterruptionResult {
        store.withLock(or: .retryablePersistenceFailure) { storage in
            func ownsReceipt(_ record: ExtensionRequestProfile.Record) -> Bool {
                record.handle == handle && record.nativeDeliveryReceipt?.matches(
                    nativeDeliveryNonce: nativeDeliveryNonce,
                    runtimeInstanceIdentifier: runtimeInstanceIdentifier
                ) == true
            }
            guard case .state(var profile) = storage.reconcileProfileAuthority(
                handle: handle,
                interrupting: ownsReceipt
            ) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .ownershipLost
            }
            if case .completed(let completion) = profile.state.records[index].state {
                guard storage.synchronizeProfile(handle.profileIdentifier) else {
                    return .retryablePersistenceFailure
                }
                if let terminal = ExtensionRequestProfileCodec.decodeResponseData(completion.response, id: handle.id),
                   case .error(let error) = terminal.payload,
                   error == ProviderResponseError.approvalInterrupted.rendered(using: store.responses.messages) {
                    return .interrupted
                }
                return .responseReady
            }
            guard ownsReceipt(profile.state.records[index]) else { return .ownershipLost }
            return storage.interruptNativeRecord(in: &profile, at: index)
        }
    }
}

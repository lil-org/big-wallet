import Foundation
import WalletDomain

extension ExtensionRequestFileStore {
    func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool = false) -> ExtensionBridge.RecoveryRequestsResult {
        withLock(or: .unavailable) { storage in
            if maintaining { storage.maintainStorage() }
            guard case .state(let profile) = storage.recoverProfile(profileIdentifier: profileIdentifier) else { return .unavailable }
            var recovery = profile.state.records.filter { $0.state.isActive && !profile.deferredEthereumRequests.contains($0.handle) }
            let completed = profile.state.records.lazy.filter(profile.shouldListCompletion)
            guard completed.isEmpty || storage.synchronizeProfile(profileIdentifier) else { return .unavailable }
            let limit = ExtensionBridge.maximumRetainedRequests
            let manualLimit = min(ExtensionBridge.maximumRequests, limit - recovery.count)
            let manual = completed.filter { $0.purpose == .manualSwitch }.prefix(manualLimit)
            recovery.append(contentsOf: manual)
            var notifiedOrigins = Set<String>()
            for record in completed.reversed() {
                guard recovery.count < limit else { break }
                if record.purpose != .manualSwitch, notifiedOrigins.insert(record.configurationKey).inserted {
                    recovery.append(record)
                }
            }
            let requests = recovery.map { record in
                RecoveryRequest(handle: record.handle, configurationKey: record.configurationKey,
                    manual: record.purpose == .manualSwitch, phase: record.phase,
                    nativeDeliveryReceipt: record.phase == .approving ? record.nativeDeliveryReceipt : nil)
            }
            let hasNotifications = !profile.state.notifications.isEmpty
            return profile.deferredEthereumRequests.isEmpty
                ? .available(requests, hasNotifications: hasNotifications)
                : .partial(requests, hasNotifications: hasNotifications)
        }
    }

    func takeConfigurationNotifications(
        profileIdentifier: UUID?, includeRetries: Bool, cycleToken: String
    ) -> [ConfigurationNotification]? {
        guard WireProtocol.validate(.privateToken, value: cycleToken) else { return nil }
        return withExistingStoreLock(unavailable: nil, missing: []) { storage in
            var profile: ExtensionRequestProfile
            switch storage.observeProfile(profileIdentifier: profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return []
            case .corrupt, .unavailable: return nil
            }
            guard !profile.state.notifications.isEmpty else { return [] }
            _ = profile.state.notifications.expire(at: clock())
            let batch = profile.state.notifications.take(includeRetries: includeRetries, cycleToken: cycleToken)
            guard !batch.isEmpty else { return [] }
            guard storage.writeProfile(profile) else { return nil }
            return batch
        }
    }

    func acknowledgeConfigurationNotifications(
        _ tokens: [UUID], profileIdentifier: UUID?
    ) -> ExtensionBridge.StoreMutationResult {
        guard !tokens.isEmpty, tokens.count <= ExtensionBridge.maximumRetainedRequests else { return .ownershipLost }
        let acknowledged = Set(tokens)
        guard acknowledged.count == tokens.count else { return .ownershipLost }
        return withExistingStoreLock(unavailable: .retryablePersistenceFailure, missing: .persisted) { storage in
            var profile: ExtensionRequestProfile
            switch storage.observeProfile(profileIdentifier: profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return .persisted
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            guard profile.state.notifications.acknowledge(acknowledged) else {
                return storage.synchronizedMutationResult(profileIdentifier)
            }
            return storage.persistMutation(profile)
        }
    }

    func authorityIsCurrent(handle: RequestHandle) -> Bool {
        withLock(or: false) { storage in
            guard case .state(let profile) = storage.recoverProfile(handle: handle),
                  let record = profile.state.records.first(where: { $0.handle == handle }),
                  record.state.isActive else { return false }
            return ExtensionRequestProfile.authorityIsCurrent(record, in: profile.state)
        }
    }

    func list(profileIdentifier: UUID?) -> ExtensionBridge.QueueResult {
        return withLock(or: .unavailable) { storage in
            guard case .state(let profile) = storage.recoverProfile(profileIdentifier: profileIdentifier) else { return .unavailable }
            let completedCount = max(
                0,
                ExtensionBridge.maximumRetainedRequests -
                    profile.state.records.filter { $0.state.isActive && !profile.deferredEthereumRequests.contains($0.handle) }.count
            )
            let completedHandles = Set(profile.state.records.lazy.filter(profile.shouldListCompletion)
                .prefix(completedCount).map(\.handle))
            var snapshots = [RequestHandle: ExtensionBridge.QueueEntry]()
            for (sequence, record) in profile.state.records.enumerated() {
                guard !profile.deferredEthereumRequests.contains(record.handle),
                      record.state.isActive || completedHandles.contains(record.handle) else { continue }
                snapshots[record.handle] = .init(handle: record.handle, configurationKey: record.configurationKey,
                                                 createdAt: record.createdAt, sequence: sequence, phase: record.phase)
            }
            if profile.deferredEthereumRequests.isEmpty { return .available(snapshots) }
            if snapshots.isEmpty { return .unavailable }
            return .partial(snapshots, deferred: profile.deferredEthereumRequests)
        }
    }

    func observeDelivery(handle: RequestHandle) -> ExtensionBridge.DeliveryObservationResult {
        withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { _, profile, index in
            let record = profile.state.records[index]
            return .found(.init(
                handle: record.handle, configurationKey: record.configurationKey,
                phase: record.phase, isManualSwitch: record.purpose == .manualSwitch,
                nativeDeliveryNonce: record.nativeDeliveryNonce, nativeDeliveryReceipt: record.nativeDeliveryReceipt
            ))
        }
    }
}

import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import CoreFoundation
import Foundation
import Synchronization

public struct CustomNetworkRecovery: Sendable {
    let archive: Data
    let backupKey: String

    static let firstBackup = "customNetworkRepair.first"
    static let secondBackup = "customNetworkRepair.second"
    static let pendingBackup = "customNetworkRepair.pending"
    static let retainedBackup = "customNetworkRepair.retained"

    init(archive: Data, backupKey: String = firstBackup) {
        self.archive = archive
        self.backupKey = backupKey
    }

    static func alternative(to key: String) -> String {
        key == firstBackup ? secondBackup : firstBackup
    }
}

public enum CustomNetworkRecoveryError: Error {
    case changed, unavailable
}

struct CustomNetworkRecoveryOperations: Sendable {
    var prepare: @Sendable (@Sendable () throws -> Void) throws -> CustomNetworkRecovery? = SharedDefaults.prepareCustomNetworkRecovery
    var recover: @Sendable (CustomNetworkRecovery, @Sendable () throws -> Void, () throws -> Void) throws -> Void = SharedDefaults.recoverCustomNetworks
    var archiveWasCleared: @Sendable () throws -> Bool = SharedDefaults.customNetworkArchiveWasCleared
}

protocol SharedPreferenceStorage: AnyObject, Sendable {
    func object(forKey key: String) -> Any?
    func dictionaryRepresentation() -> [String: Any]
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    @discardableResult func synchronize() -> Bool
}

// UserDefaults documents concurrent access; arbitrary storage conformers must provide their own Sendable implementation.
final class UserDefaultsPreferenceStorage: SharedPreferenceStorage, @unchecked Sendable {
    private let defaults: UserDefaults

    private init(_ defaults: UserDefaults) { self.defaults = defaults }

    init?(suiteName: String) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        self.defaults = defaults
    }

    static let standard = UserDefaultsPreferenceStorage(.standard)

    func object(forKey key: String) -> Any? { defaults.object(forKey: key) }
    func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    func bool(forKey key: String) -> Bool { defaults.bool(forKey: key) }
    func set(_ value: Any?, forKey key: String) { defaults.set(value, forKey: key) }
    func removeObject(forKey key: String) { defaults.removeObject(forKey: key) }
    @discardableResult func synchronize() -> Bool { defaults.synchronize() }
    func data(forKey key: String) -> Data? { defaults.data(forKey: key) }
    func removePersistentDomain(forName name: String) { defaults.removePersistentDomain(forName: name) }
    func setPersistentDomain(_ domain: [String: Any], forName name: String) { defaults.setPersistentDomain(domain, forName: name) }
    func persistentDomain(forName name: String) -> [String: Any]? { defaults.persistentDomain(forName: name) }
    func dictionaryRepresentation() -> [String: Any] { defaults.dictionaryRepresentation() }
}

struct SharedDefaults {

#if os(macOS)
    static let suiteName = "8DXC3N7E7P.group.org.lil.wallet"
#else
    static let suiteName = "group.org.lil.wallet"
#endif
    static var defaults: (any SharedPreferenceStorage)? {
        return UserDefaultsPreferenceStorage(suiteName: suiteName)
    }

    static var containerURL: URL? {
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suiteName)
    }

    static let customEthereumNetworksKey = "customEthereumNetworks"
    private static let clearedCustomNetworks = Data("[]".utf8)
    private static let customEthereumNetworkNodeKeyPrefix = "customEthereumNetworkNode_"
    private static let customNetworksStorageLock = Mutex(())
    private static let customNetworksStorageFileLock = CrossProcessFileLock(
        fileURL: containerURL?.appendingPathComponent(
            ".custom-ethereum-networks.lock",
            isDirectory: false
        ),
        directoryBoundary: containerURL
    )
    private static let customNetworksStorageLockTimeoutNanoseconds: UInt64 = 1_000_000_000
    private static let customNetworksStorageLockPollNanoseconds: UInt64 = 10_000_000

    static func synchronize() {
        defaults?.synchronize()
    }

    static func customNetworkArchiveWasCleared() throws -> Bool {
        guard let defaults else { throw CustomNetworkRecoveryError.unavailable }
        return try customNetworkArchiveWasCleared(in: defaults, crossProcessLock: customNetworksStorageFileLock)
    }

    static func customNetworkArchiveWasCleared(
        in defaults: any SharedPreferenceStorage, crossProcessLock: CrossProcessFileLock? = nil,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool = { $0.synchronize() }
    ) throws -> Bool {
        let (cleared, pending) = try withRecoveryStorage(defaults, crossProcessLock: nil, synchronizeDefaults: synchronizeDefaults) {
            let value = defaults.object(forKey: customEthereumNetworksKey)
            return (value == nil || value as? Data == clearedCustomNetworks,
                    defaults.object(forKey: CustomNetworkRecovery.pendingBackup) != nil)
        }
        guard cleared && pending else { return cleared }
        if let crossProcessLock, (try? crossProcessLock.tryAcquire()) != true { return true }
        defer { crossProcessLock?.release() }
        withCustomNetworksStorageLock {
            guard synchronizeDefaults(defaults) else { return }
            finishNetworkRepair(in: defaults, synchronize: synchronizeDefaults)
        }
        return true
    }

    static func prepareCustomNetworkRecovery(validateAccess: @Sendable () throws -> Void) throws -> CustomNetworkRecovery? {
        guard let defaults else { throw CustomNetworkRecoveryError.unavailable }
        return try prepareCustomNetworkRecovery(from: defaults, crossProcessLock: customNetworksStorageFileLock,
            validateAccess: validateAccess)
    }

    static func recoverCustomNetworks(_ recovery: CustomNetworkRecovery, validateAccess: @Sendable () throws -> Void,
                                      beforeReset: () throws -> Void) throws {
        guard let defaults else { throw CustomNetworkRecoveryError.unavailable }
        try recoverCustomNetworks(recovery, in: defaults, crossProcessLock: customNetworksStorageFileLock,
            beforeReset: beforeReset, validateAccess: validateAccess)
    }

    static func prepareCustomNetworkRecovery(
        from defaults: any SharedPreferenceStorage,
        crossProcessLock: CrossProcessFileLock? = nil,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool = { $0.synchronize() },
        validateAccess: () throws -> Void
    ) throws -> CustomNetworkRecovery? {
        try withRecoveryStorage(defaults, crossProcessLock: crossProcessLock, synchronizeDefaults: synchronizeDefaults) {
            try validateAccess()
            try Task.checkCancellation()
            finishNetworkRepair(in: defaults, synchronize: synchronizeDefaults)
            guard case .corrupt = customNetworksArchive(in: defaults) else { return nil }
            guard let snapshot = customNetworkRecoverySnapshot(in: defaults),
                  let archive = try? PropertyListSerialization.data(fromPropertyList: snapshot,
                      format: .binary, options: 0) else { throw CustomNetworkRecoveryError.unavailable }
            return CustomNetworkRecovery(archive: archive, backupKey: repairSlot(for: snapshot, in: defaults))
        }
    }

    static func recoverCustomNetworks(
        _ recovery: CustomNetworkRecovery,
        in defaults: any SharedPreferenceStorage,
        crossProcessLock: CrossProcessFileLock? = nil,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool = { $0.synchronize() },
        beforeReset: () throws -> Void = {},
        validateAccess: () throws -> Void
    ) throws {
        try withRecoveryStorage(defaults, crossProcessLock: crossProcessLock, synchronizeDefaults: synchronizeDefaults) {
            try validateAccess()
            try Task.checkCancellation()
            guard case .corrupt = customNetworksArchive(in: defaults),
                  let snapshot = customNetworkRecoverySnapshot(in: defaults),
                  let original = snapshot["archive"],
                  let expected = try? PropertyListSerialization.propertyList(from: recovery.archive, format: nil) as? [String: Any],
                  recoveryPropertyListsMatch(snapshot, expected) else {
                throw CustomNetworkRecoveryError.changed
            }
            guard repairSlot(for: snapshot, in: defaults) == recovery.backupKey else {
                throw CustomNetworkRecoveryError.changed
            }
            if !backupMatches(snapshot, key: recovery.backupKey, in: defaults) {
                defaults.set(recovery.archive, forKey: recovery.backupKey)
            }
            guard synchronizeDefaults(defaults),
                  backupMatches(snapshot, key: recovery.backupKey, in: defaults)
            else { throw CustomNetworkRecoveryError.unavailable }
            try Task.checkCancellation()
            try validateAccess()
            try Task.checkCancellation()
            try beforeReset()
            try validateAccess()
            try Task.checkCancellation()
            let previousPending = defaults.object(forKey: CustomNetworkRecovery.pendingBackup)
            defaults.set(recovery.backupKey, forKey: CustomNetworkRecovery.pendingBackup)
            guard defaults.string(forKey: CustomNetworkRecovery.pendingBackup) == recovery.backupKey else {
                restore(previousPending, forKey: CustomNetworkRecovery.pendingBackup, in: defaults)
                throw CustomNetworkRecoveryError.unavailable
            }
            defaults.set(clearedCustomNetworks, forKey: customEthereumNetworksKey)
            guard synchronizeDefaults(defaults),
                  defaults.object(forKey: customEthereumNetworksKey) as? Data == clearedCustomNetworks,
                  let pending = pendingNetworkRepair(in: defaults, matching: snapshot),
                  pending.key == recovery.backupKey else {
                defaults.set(original, forKey: customEthereumNetworksKey)
                restore(previousPending, forKey: CustomNetworkRecovery.pendingBackup, in: defaults)
                _ = synchronizeDefaults(defaults)
                throw CustomNetworkRecoveryError.unavailable
            }
            finishNetworkRepair(pending, in: defaults, synchronize: synchronizeDefaults)
        }
    }

    private static func repairSlot(for snapshot: [String: Any], in defaults: any SharedPreferenceStorage) -> String {
        let first = CustomNetworkRecovery.firstBackup
        let second = CustomNetworkRecovery.secondBackup
        if backupMatches(snapshot, key: first, in: defaults) { return first }
        if backupMatches(snapshot, key: second, in: defaults) { return second }
        let protectedKey = pendingNetworkRepair(in: defaults)?.key
            ?? defaults.string(forKey: CustomNetworkRecovery.retainedBackup)
        return protectedKey == first ? second : first
    }

    private static func backupMatches(_ snapshot: [String: Any], key: String, in defaults: any SharedPreferenceStorage) -> Bool {
        guard let data = defaults.object(forKey: key) as? Data,
              let saved = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return false }
        return recoveryPropertyListsMatch(snapshot, saved)
    }

    private typealias PendingNetworkRepair = (key: String, data: Data, overrides: [String: Any])

    private static func pendingNetworkRepair(
        in defaults: any SharedPreferenceStorage, matching expected: [String: Any]? = nil
    ) -> PendingNetworkRepair? {
        guard let key = defaults.string(forKey: CustomNetworkRecovery.pendingBackup),
              key == CustomNetworkRecovery.firstBackup || key == CustomNetworkRecovery.secondBackup,
              let data = defaults.object(forKey: key) as? Data,
              let snapshot = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              snapshot["archive"] != nil, let overrides = snapshot["nodeOverrides"] as? [String: Any] else { return nil }
        if let expected, !recoveryPropertyListsMatch(snapshot, expected) { return nil }
        return (key, data, overrides)
    }

    private static func finishNetworkRepair(_ verified: PendingNetworkRepair? = nil, in defaults: any SharedPreferenceStorage,
                                            synchronize: (any SharedPreferenceStorage) -> Bool) {
        guard let (key, data, overrides) = verified ?? pendingNetworkRepair(in: defaults) else { return }
        let archive = defaults.object(forKey: customEthereumNetworksKey)
        var removed = [String]()
        if archive == nil || archive as? Data == clearedCustomNetworks {
            for (name, original) in overrides where name.hasPrefix(customEthereumNetworkNodeKeyPrefix) {
                guard let chainID = Int(name.dropFirst(customEthereumNetworkNodeKeyPrefix.count)), chainID > 0,
                      name == customEthereumNetworkNodeKey(chainId: chainID),
                      let current = defaults.object(forKey: name), recoveryPropertyListsMatch(current, original) else { continue }
                defaults.removeObject(forKey: name)
                removed.append(name)
            }
        } else if case .corrupt = customNetworksArchive(in: defaults) {
            return
        }

        let previous = CustomNetworkRecovery.alternative(to: key)
        defaults.set(key, forKey: CustomNetworkRecovery.retainedBackup)
        defaults.removeObject(forKey: previous)
        guard synchronize(defaults),
              defaults.object(forKey: key) as? Data == data,
              defaults.string(forKey: CustomNetworkRecovery.retainedBackup) == key,
              defaults.object(forKey: previous) == nil,
              removed.allSatisfy({ defaults.object(forKey: $0) == nil }),
              defaults.string(forKey: CustomNetworkRecovery.pendingBackup) == key else { return }
        defaults.removeObject(forKey: CustomNetworkRecovery.pendingBackup)
        _ = synchronize(defaults)
    }

    private static func customNetworkRecoverySnapshot(in defaults: any SharedPreferenceStorage) -> [String: Any]? {
        let preferences = defaults.dictionaryRepresentation()
        guard let archive = preferences[customEthereumNetworksKey] else { return nil }
        let overrides = preferences.filter { $0.key.hasPrefix(customEthereumNetworkNodeKeyPrefix) }
        return ["archive": archive, "nodeOverrides": overrides]
    }

    private static func recoveryPropertyListsMatch(_ lhs: Any, _ rhs: Any) -> Bool {
        switch (lhs, rhs) {
        case (let lhs as NSDictionary, let rhs as NSDictionary):
            guard lhs.count == rhs.count else { return false }
            return lhs.allSatisfy { key, value in
                guard let key = key as? String, let other = rhs[key] else { return false }
                return recoveryPropertyListsMatch(value, other)
            }
        case (let lhs as NSArray, let rhs as NSArray):
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { recoveryPropertyListsMatch($0.0, $0.1) }
        case (let lhs as NSNumber, let rhs as NSNumber):
            let type = CFGetTypeID(lhs)
            guard type == CFGetTypeID(rhs) else { return false }
            if type == CFBooleanGetTypeID() { return lhs.boolValue == rhs.boolValue }
            guard type == CFNumberGetTypeID() else { return false }
            let lhsIsReal = ["f", "d"].contains(String(cString: lhs.objCType))
            let rhsIsReal = ["f", "d"].contains(String(cString: rhs.objCType))
            guard lhsIsReal == rhsIsReal else { return false }
            return lhs.isEqual(to: rhs)
        case (let lhs as NSString, let rhs as NSString):
            return lhs.isEqual(rhs)
        case (let lhs as NSData, let rhs as NSData):
            return lhs.isEqual(rhs)
        case (let lhs as NSDate, let rhs as NSDate):
            return lhs.isEqual(rhs)
        default:
            return false
        }
    }

    private static func withRecoveryStorage<T>(
        _ defaults: any SharedPreferenceStorage,
        crossProcessLock: CrossProcessFileLock?,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool,
        operation: () throws -> T
    ) throws -> T {
        try Task.checkCancellation()
        if let crossProcessLock {
            do {
                try crossProcessLock.acquire(timeoutNanoseconds: customNetworksStorageLockTimeoutNanoseconds,
                    pollNanoseconds: customNetworksStorageLockPollNanoseconds)
            } catch { throw CustomNetworkRecoveryError.unavailable }
        }
        defer { crossProcessLock?.release() }
        return try withCustomNetworksStorageLock {
            try Task.checkCancellation()
            guard synchronizeDefaults(defaults) else { throw CustomNetworkRecoveryError.unavailable }
            return try operation()
        }
    }


    static func insertNetwork(
        _ network: EthereumNetworkFromDapp
    ) -> CustomNetworkInsertionResult {
        guard let defaults else { return .unavailable }
        let result = insertNetwork(
            network,
            to: defaults,
            crossProcessLock: customNetworksStorageFileLock
        )
        if result.succeeded {
            CustomNetworkCache.shared.invalidate()
            CustomNetworkChangeNotification.post()
        }
        return result
    }

    static func insertNetwork(
        _ network: EthereumNetworkFromDapp,
        to defaults: any SharedPreferenceStorage
    ) -> CustomNetworkInsertionResult {
        return insertNetwork(network, to: defaults, crossProcessLock: nil)
    }

    static func insertNetwork(
        _ network: EthereumNetworkFromDapp,
        to defaults: any SharedPreferenceStorage,
        crossProcessLock: CrossProcessFileLock?,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool = { $0.synchronize() }
    ) -> CustomNetworkInsertionResult {
        guard let chainId = Int(hexString: network.chainId),
              chainId > 0,
              network.nativeCurrency.hasValidDecimals else {
            return .unavailable
        }

        if let crossProcessLock {
            do {
                guard try crossProcessLock.tryAcquire() else { return .busy }
            } catch {
                return .unavailable
            }
        }
        defer { crossProcessLock?.release() }

        return customNetworksStorageLock.withLockIfAvailable { _ in
            guard synchronizeDefaults(defaults) else { return .unavailable }
            finishNetworkRepair(in: defaults, synchronize: synchronizeDefaults)

            let storedNetworks: [EthereumNetworkFromDapp]
            let requiresRepair: Bool
            switch customNetworksArchive(in: defaults) {
            case .missing:
                storedNetworks = []
                requiresRepair = false
            case .decoded(let networks):
                storedNetworks = networks
                requiresRepair = false
            case .corrupt(let recoveredRecords):
                storedNetworks = recoveredRecords
                requiresRepair = true
            }

            if let existing = storedNetworks.last(where: {
                Int(hexString: $0.chainId) == chainId
            }) {
                let requestedRPCURLs = CustomNetworkDefinition.requestedRPCURLs(
                    for: network
                )
                guard !requestedRPCURLs.isEmpty,
                      let existingRPCURL = CustomNetworkDefinition.storedRPCURL(
                    for: existing,
                    legacyOverride: defaults.string(
                        forKey: customEthereumNetworkNodeKey(chainId: chainId)
                    )
                ) else {
                    return .unavailable
                }
                guard requestedRPCURLs.contains(where: { requestedRPCURL in
                    CustomNetworkDefinition.matches(
                        requested: network,
                        requestedRPCURL: requestedRPCURL,
                        existing: existing,
                        existingRPCURL: existingRPCURL
                    )
                }) else {
                    return .conflict
                }
                return .matching
            }

            guard !requiresRepair else { return .repairRequired }
            guard network.defaultRpcURL != nil else { return .unavailable }

            var networkToStore = network
            networkToStore.blockExplorerUrls = []
            networkToStore.rpcUrls = network.rpcUrls.compactMap {
                CustomEthereumRPC.url(from: $0)?.absoluteString
            }
            guard let encoded = try? JSONEncoder().encode(
                storedNetworks + [networkToStore]
            ) else {
                return .unavailable
            }

            let overrideKey = customEthereumNetworkNodeKey(chainId: chainId)
            let previousArchive = defaults.object(forKey: customEthereumNetworksKey)
            let previousOverride = defaults.object(forKey: overrideKey)
            defaults.set(encoded, forKey: customEthereumNetworksKey)
            defaults.removeObject(forKey: overrideKey)
            guard synchronizeDefaults(defaults) else {
                restore(previousArchive, forKey: customEthereumNetworksKey, in: defaults)
                restore(previousOverride, forKey: overrideKey, in: defaults)
                _ = synchronizeDefaults(defaults)
                return .unavailable
            }
            return .inserted
        } ?? .busy
    }

    static func acquireCustomNetwork(_ reviewed: EthereumNetwork) throws(WalletAccountAvailability.AcquisitionError) -> WalletAccountAvailabilityLease? {
        guard let defaults else { return nil }
        return try acquireCustomNetwork(reviewed, from: defaults, lock: customNetworksStorageFileLock)
    }

    static func acquireCustomNetwork(_ reviewed: EthereumNetwork, from defaults: any SharedPreferenceStorage,
                                     lock: AuthorityFileLock) throws(WalletAccountAvailability.AcquisitionError) -> WalletAccountAvailabilityLease? {
        try WalletAccountAvailability.acquireNetwork(reviewed, lock: lock) {
            switch loadCustomNetworkSnapshotResult(from: defaults) {
            case .loaded(let snapshot), .corrupt(let snapshot):
                return snapshot.entriesByChainId[reviewed.chainId]?.resolvedNetwork.network
            case .unavailable: return nil
            }
        }
    }

    static func loadCustomNetworkSnapshot() -> CustomNetworkSnapshotLoadResult {
        guard let defaults else { return .unavailable }
        return loadCustomNetworkSnapshotResult(from: defaults, crossProcessLock: customNetworksStorageFileLock)
    }

    static func loadCustomNetworkSnapshotResult(
        from defaults: any SharedPreferenceStorage,
        crossProcessLock: CrossProcessFileLock? = nil,
        synchronizeDefaults: (any SharedPreferenceStorage) -> Bool = { $0.synchronize() }
    ) -> CustomNetworkSnapshotLoadResult {
        if let crossProcessLock {
            do {
                try crossProcessLock.acquire(
                    timeoutNanoseconds: customNetworksStorageLockTimeoutNanoseconds,
                    pollNanoseconds: customNetworksStorageLockPollNanoseconds
                )
            } catch {
                return .unavailable
            }
        }
        defer { crossProcessLock?.release() }
        return withCustomNetworksStorageLock {
            guard synchronizeDefaults(defaults) else { return .unavailable }
            finishNetworkRepair(in: defaults, synchronize: synchronizeDefaults)
            return customNetworkSnapshotResult(in: defaults)
        }
    }

    private static func customNetworkSnapshotResult(in defaults: any SharedPreferenceStorage) -> CustomNetworkSnapshotLoadResult {
        let records: [EthereumNetworkFromDapp]
        let requiresRepair: Bool
        switch customNetworksArchive(in: defaults) {
        case .missing:
            return .loaded(.empty)
        case .decoded(let decodedRecords):
            records = decodedRecords
            requiresRepair = false
        case .corrupt(let recoveredRecords):
            records = recoveredRecords
            requiresRepair = true
        }
        let snapshot = CustomNetworkSnapshot(records: records) { chainId in
            defaults.string(forKey: customEthereumNetworkNodeKey(chainId: chainId))
        }
        return requiresRepair ? .corrupt(recovered: snapshot) : .loaded(snapshot)
    }

    static func customEthereumNetworkNodeKey(chainId: Int) -> String {
        return customEthereumNetworkNodeKeyPrefix + String(chainId)
    }

    private enum CustomNetworksArchive {
        case missing
        case decoded([EthereumNetworkFromDapp])
        case corrupt(recoveredRecords: [EthereumNetworkFromDapp])
    }

    private static func customNetworksArchive(in defaults: any SharedPreferenceStorage) -> CustomNetworksArchive {
        guard let storedValue = defaults.object(forKey: customEthereumNetworksKey) else {
            return .missing
        }
        guard let data = storedValue as? Data else {
            return .corrupt(recoveredRecords: [])
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [Any] else {
            return .corrupt(recoveredRecords: [])
        }
        let decoder = JSONDecoder()
        let records = values.compactMap { value -> EthereumNetworkFromDapp? in
            guard JSONSerialization.isValidJSONObject(value),
                  let recordData = try? JSONSerialization.data(withJSONObject: value),
                  let record = try? decoder.decode(
                      EthereumNetworkFromDapp.self,
                      from: recordData
                  ),
                  let chainId = Int(hexString: record.chainId),
                  chainId > 0,
                  record.nativeCurrency.hasValidDecimals,
                  CustomNetworkDefinition.storedRPCURL(
                      for: record,
                      legacyOverride: defaults.string(
                          forKey: customEthereumNetworkNodeKey(chainId: chainId)
                      )
                  ) != nil else {
                return nil
            }
            return record
        }
        return records.count == values.count ? .decoded(records) : .corrupt(recoveredRecords: records)
    }

    private static func restore(
        _ value: Any?,
        forKey key: String,
        in defaults: any SharedPreferenceStorage
    ) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func withCustomNetworksStorageLock<T>(_ body: () throws -> T) rethrows -> T {
        try customNetworksStorageLock.withLock { _ in try body() }
    }

}

final class CustomNetworkCache: Sendable {
    static let shared = CustomNetworkCache(
        loader: { SharedDefaults.loadCustomNetworkSnapshot() },
        observesDarwinChanges: true
    )

    private final class InvalidationToken: Sendable {}

    private enum LoadResult: Sendable {
        case completed(CustomNetworkSnapshotLoadResult)
        case superseded
    }

    private struct State {
        var cachedSnapshot: CustomNetworkSnapshot?
        var needsReload = true
        var invalidationToken = InvalidationToken()
        var changeObserver: DarwinNotificationObserver?
    }

    private let state = Mutex(State())
    private let reload = Mutex(())
    private let loader: @Sendable () -> CustomNetworkSnapshotLoadResult

    init(loader: @escaping @Sendable () -> CustomNetworkSnapshotLoadResult,
         observesDarwinChanges: Bool = false) {
        self.loader = loader
        if observesDarwinChanges {
            let observer = DarwinNotificationObserver(
                name: CustomNetworkChangeNotification.name
            ) { [weak self] in
                self?.invalidate()
            }
            state.withLock { $0.changeObserver = observer }
        }
    }

    func snapshot() -> CustomNetworkSnapshot {
        if let cached = state.withLock({ $0.needsReload ? nil : $0.cachedSnapshot }) { return cached }
        return reload.withLock { _ in
            if let cached = state.withLock({ $0.needsReload ? nil : $0.cachedSnapshot }) { return cached }
            if case .superseded = loadSnapshot() { _ = loadSnapshot() }
            return state.withLock { $0.cachedSnapshot ?? .empty }
        }
    }

    func refreshSnapshot() -> CustomNetworkSnapshotLoadResult {
        refreshSnapshotIfAvailable() ?? .unavailable
    }

    @concurrent
    func refreshSnapshotWhenAvailable(
        until deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(1)
    ) async -> CustomNetworkSnapshotLoadResult {
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let result = refreshSnapshotIfAvailable() {
                return Task.isCancelled ? .unavailable : result
            }
            do { try await Task.sleep(for: .milliseconds(10)) }
            catch { return .unavailable }
        }
        return .unavailable
    }

    private func refreshSnapshotIfAvailable() -> CustomNetworkSnapshotLoadResult? {
        reload.withLockIfAvailable { _ in
            switch loadSnapshot() {
            case .completed(let result): return result
            case .superseded: return .unavailable
            }
        }
    }

    func routingSnapshot() -> CustomNetworkSnapshot? {
        reload.withLock { _ in
            if let cached = state.withLock({ $0.needsReload ? nil : $0.cachedSnapshot }) { return cached }
            if case .superseded = loadSnapshot() { _ = loadSnapshot() }
            return state.withLock { $0.needsReload ? nil : $0.cachedSnapshot }
        }
    }

    private func loadSnapshot() -> LoadResult {
        let token = state.withLock { $0.invalidationToken }
        let result = loader()
        return state.withLock { state in
            guard state.invalidationToken === token else {
                state.cachedSnapshot = nil
                return .superseded
            }
            switch result {
            case .loaded(let snapshot), .corrupt(let snapshot):
                state.cachedSnapshot = snapshot
                state.needsReload = false
            case .unavailable:
                state.needsReload = true
            }
            return .completed(result)
        }
    }

    func invalidate() {
        state.withLock {
            $0.needsReload = true
            $0.invalidationToken = InvalidationToken()
        }
    }
}

enum CustomNetworkChangeNotification {

    static let identifier = "org.lil.wallet.customEthereumNetworksDidChange.v1"
    static var name: CFNotificationName { CFNotificationName(rawValue: identifier as CFString) }

    static func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            name,
            nil,
            nil,
            true
        )
    }

}

private final class DarwinNotificationObserver: Sendable {

    private let identifier: String
    private var name: CFNotificationName { CFNotificationName(rawValue: identifier as CFString) }
    private let callback: @Sendable () -> Void

    init(name: CFNotificationName, callback: @escaping @Sendable () -> Void) {
        identifier = name.rawValue as String
        self.callback = callback

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let notificationObserver = Unmanaged<DarwinNotificationObserver>
                    .fromOpaque(observer)
                    .takeUnretainedValue()
                notificationObserver.callback()
            },
            name.rawValue,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            name,
            nil
        )
    }

}

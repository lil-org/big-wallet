import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation
import Synchronization

final class Defaults: Sendable {
    enum StorageError: Error { case unavailable }
    typealias LegacyPreferencesReader = @Sendable () -> [String: Any]?

    enum LegacyMigration: Sendable {
        case disabled
        case owner(LegacyPreferencesReader)
        case observer
    }

    private enum Keys {
        static let walletsAndAccountsNames = "walletsAndAccountsNames"
        static let latestReviewRequestDate = "latestReviewRequestDate"
        static let reviewRequestsGoodMomentsCount = "reviewRequestsGoodMomentsCount"
        static let didMigrateLegacyDefaults = "didMigrateLegacyDefaults"
        static let legacy = [walletsAndAccountsNames, latestReviewRequestDate, reviewRequestsGoodMomentsCount]
    }

    static let shared: Defaults = {
        guard let storage = SharedDefaults.defaults else {
            return Defaults(storage: UserDefaultsPreferenceStorage.standard)
        }
        let migration: LegacyMigration = Bundle.main.bundleIdentifier == "org.lil.wallet"
            ? .owner(legacyPreferences) : .observer
        return Defaults(storage: storage, fileLock: namesLock(in: SharedDefaults.containerURL),
                        migration: migration,
                        onLegacyNamesMigrated: { WalletStoreSync.postExternalChange(.walletNamesChanged) })
    }()

    private let storage: any SharedPreferenceStorage
    private let fileLock: CrossProcessFileLock?
    private let storageLock = Mutex(())
    private let migration: LegacyMigration
    private let onLegacyNamesMigrated: @Sendable () -> Void

    init(storage: any SharedPreferenceStorage, fileLock: CrossProcessFileLock? = nil,
         migration: LegacyMigration = .disabled,
         onLegacyNamesMigrated: @escaping @Sendable () -> Void = {}) {
        self.storage = storage
        self.fileLock = fileLock
        self.migration = migration
        self.onLegacyNamesMigrated = onLegacyNamesMigrated
    }

    static func namesLock(in directory: URL?) -> CrossProcessFileLock {
        CrossProcessFileLock(fileURL: directory?.appendingPathComponent(".wallet-names.lock"), directoryBoundary: directory)
    }

    func withStorage<T>(_ operation: (any SharedPreferenceStorage) throws -> T) throws -> T {
        var migratedNames = false
        defer {
            if migratedNames {
                NotificationCenter.default.post(name: .walletNamesChanged, object: self)
                onLegacyNamesMigrated()
            }
        }
        return try storageLock.withLock { _ in
            try fileLock?.acquire(timeoutNanoseconds: 1_000_000_000, pollNanoseconds: 10_000_000)
            defer { fileLock?.release() }
            guard storage.synchronize() else { throw StorageError.unavailable }
            if case .owner(let read) = migration,
               !storage.bool(forKey: Keys.didMigrateLegacyDefaults), let legacy = read() {
                migratedNames = try migrateLegacyDefaults(legacy, to: storage)
            }
            return try operation(storage)
        }
    }

    static func readNames(from storage: any SharedPreferenceStorage) -> [String: String] {
        let entries = storage.object(forKey: Keys.walletsAndAccountsNames) as? [String: Any]
        return entries?.compactMapValues { $0 as? String } ?? [:]
    }

    static func writeNames(_ names: [String: String], to storage: any SharedPreferenceStorage) throws {
        let key = Keys.walletsAndAccountsNames
        let previous = storage.object(forKey: key)
        storage.set(names, forKey: key)
        guard storage.synchronize() else {
            storage.set(previous, forKey: key)
            _ = storage.synchronize()
            throw StorageError.unavailable
        }
    }

    func mayImportLegacyNames(from storage: any SharedPreferenceStorage) -> Bool {
        if case .disabled = migration { return false }
        return !storage.bool(forKey: Keys.didMigrateLegacyDefaults)
    }

    var requiresLegacyOwner: Bool {
        if case .observer = migration { return true }
        return false
    }

    private func migrateLegacyDefaults(_ legacy: [String: Any], to sharedDefaults: any SharedPreferenceStorage) throws -> Bool {
        let keys = Keys.legacy + [Keys.didMigrateLegacyDefaults]
        let original = keys.map { sharedDefaults.object(forKey: $0) }
        let namesChanged = Self.migrateWalletNames(legacy[Keys.walletsAndAccountsNames], to: sharedDefaults)
        Self.migrateReviewRequestDate(legacy[Keys.latestReviewRequestDate], to: sharedDefaults)
        Self.migrateReviewRequestsCount(legacy[Keys.reviewRequestsGoodMomentsCount], to: sharedDefaults)
        sharedDefaults.set(true, forKey: Keys.didMigrateLegacyDefaults)
        guard sharedDefaults.synchronize() else {
            for (key, value) in zip(keys, original) { sharedDefaults.set(value, forKey: key) }
            guard sharedDefaults.synchronize() else { throw StorageError.unavailable }
            return false
        }
        return namesChanged
    }

    private static func migrateWalletNames(_ value: Any?, to sharedDefaults: any SharedPreferenceStorage) -> Bool {
        guard let legacyNames = legacyStringDictionary(value) else { return false }
        guard !legacyNames.isEmpty else { return false }

        let sharedNames = readNames(from: sharedDefaults)
        let mergedNames = legacyNames.merging(sharedNames) { _, sharedName in sharedName }
        guard mergedNames != sharedNames else { return false }
        sharedDefaults.set(mergedNames, forKey: Keys.walletsAndAccountsNames)
        return true
    }

    private static func migrateReviewRequestDate(_ value: Any?, to sharedDefaults: any SharedPreferenceStorage) {
        guard let legacyDate = value as? Date else { return }
        if let sharedDate = sharedDefaults.object(forKey: Keys.latestReviewRequestDate) as? Date,
           sharedDate >= legacyDate {
            return
        }
        sharedDefaults.set(legacyDate, forKey: Keys.latestReviewRequestDate)
    }

    private static func migrateReviewRequestsCount(_ value: Any?, to sharedDefaults: any SharedPreferenceStorage) {
        guard let legacyCount = legacyInteger(value) else { return }
        let sharedObject = sharedDefaults.object(forKey: Keys.reviewRequestsGoodMomentsCount)
        if sharedObject != nil, sharedDefaults.integer(forKey: Keys.reviewRequestsGoodMomentsCount) >= legacyCount {
            return
        }
        sharedDefaults.set(legacyCount, forKey: Keys.reviewRequestsGoodMomentsCount)
    }

    private static func legacyStringDictionary(_ object: Any?) -> [String: String]? {
        if let dictionary = object as? [String: String] {
            return dictionary
        }
        if let dictionary = object as? NSDictionary {
            var strings = [String: String]()
            for (key, value) in dictionary {
                guard let key = key as? String, let value = value as? String else { continue }
                strings[key] = value
            }
            return strings
        }
        return nil
    }

    private static func legacyInteger(_ object: Any?) -> Int? {
        if let count = object as? Int {
            return count
        }
        if let count = object as? NSNumber {
            return count.intValue
        }
        return nil
    }

    private static func legacyPreferences() -> [String: Any]? {
        let standard = UserDefaults.standard
        guard standard.synchronize() else { return nil }
        return Keys.legacy.reduce(into: [:]) { $0[$1] = standard.object(forKey: $1) }
    }

    static func recordReviewRequest(at date: Date) {
        try? shared.withStorage { storage in
            if let previous = storage.object(forKey: Keys.latestReviewRequestDate) as? Date, previous >= date { return }
            storage.set(date, forKey: Keys.latestReviewRequestDate)
            _ = storage.synchronize()
        }
    }
}

import Foundation
import WalletDomain
import Synchronization

public final class WalletsMetadataService: NSObject, Sendable {
    private static let deletionKey = "pendingWalletNameDeletions"
    private let preferences: Defaults
    private let readOnly: Bool
    private struct RefreshState {
        var task: Task<Void, Never>?
        var refreshAgain = false
        var deletedWalletIDs = Set<String>()
    }
    private enum RefreshResult {
        case success
        case failed(pendingDeletions: Set<String>)
    }
    private let refreshState = Mutex(RefreshState())
    private let names = Mutex([String: String]())
    private let postChange: @Sendable () -> Void

    var namesReadPending: Bool { refreshState.withLock { $0.task != nil } }

    init(preferences: Defaults, readOnly: Bool = false, postChange: @escaping @Sendable () -> Void = {}) {
        self.preferences = preferences
        self.readOnly = readOnly
        self.postChange = postChange
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(legacyNamesMigrated(_:)),
                                               name: .walletNamesChanged, object: preferences)
    }

    deinit { NotificationCenter.default.removeObserver(self, name: .walletNamesChanged, object: preferences) }

    @objc private func legacyNamesMigrated(_: Notification) { refresh() }

    convenience init(storage: any SharedPreferenceStorage, postChange: @escaping @Sendable () -> Void = {}) {
        self.init(preferences: Defaults(storage: storage), postChange: postChange)
    }

    static func live(readOnly: Bool = false) -> WalletsMetadataService {
        WalletsMetadataService(preferences: .shared, readOnly: readOnly) {
            WalletStoreSync.postLocalAndExternalChange(.walletNamesChanged)
        }
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        scheduleRefresh(force: true)
    }

    @discardableResult
    func refreshIfNeeded() -> Task<Void, Never> {
        scheduleRefresh(force: false)
    }

    @discardableResult
    func removeNames(forDeletedWalletID walletID: String) -> Task<Void, Never> {
        scheduleRefresh(force: true, deleting: walletID)
    }

    private func scheduleRefresh(force: Bool, deleting walletID: String? = nil) -> Task<Void, Never> {
        refreshState.withLock { state in
            if let walletID { state.deletedWalletIDs.insert(walletID) }
            if let task = state.task {
                state.refreshAgain = state.refreshAgain || force
                return task
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await finishRefresh()
            }
            state.task = task
            return task
        }
    }

    public func reload() async { await refresh().value }

    func waitForRefresh() async {
        if let task = refreshState.withLock({ $0.task }) { await task.value }
    }

    @concurrent private func finishRefresh() async {
        var retried = false
        while true {
            let deletedWalletIDs = refreshState.withLock { state in
                state.refreshAgain = false
                defer { state.deletedWalletIDs.removeAll() }
                return state.deletedWalletIDs
            }
            let result = refreshNames(removing: deletedWalletIDs)
            let refreshAgain = refreshState.withLock { state in
                if case .failed(let unfinished) = result, !readOnly {
                    state.deletedWalletIDs.formUnion(unfinished)
                    if !retried {
                        retried = true
                        return true
                    }
                }
                if state.refreshAgain { return true }
                state.task = nil
                return false
            }
            if !refreshAgain { return }
        }
    }

    private func refreshNames(removing walletIDs: Set<String>) -> RefreshResult {
        var deleted = walletIDs
        var storageChanged = false
        var cacheChanged = false
        defer {
            if storageChanged { postChange() }
            else if cacheChanged { WalletStoreSync.postLocalChange(.walletDisplayNamesChanged) }
        }
        do {
            try preferences.withStorage { storage in
                var current = Defaults.readNames(from: storage)
                defer { cacheChanged = replaceNames(current) }
                guard !readOnly else { return }
                let pending = Set(storage.object(forKey: Self.deletionKey) as? [String] ?? [])
                deleted.formUnion(pending)
                guard !deleted.isEmpty else { return }
                if deleted != pending {
                    storage.set(deleted.sorted(), forKey: Self.deletionKey)
                    guard storage.synchronize() else { throw Defaults.StorageError.unavailable }
                }
                if !preferences.mayImportLegacyNames(from: storage) {
                    let retained = current.filter { entry in
                        !deleted.contains { entry.key == $0 || Self.isAccountKey(entry.key, for: $0) }
                    }
                    if retained != current {
                        try Defaults.writeNames(retained, to: storage)
                        current = retained
                        storageChanged = true
                    }
                    storage.removeObject(forKey: Self.deletionKey)
                    guard storage.synchronize() else { throw Defaults.StorageError.unavailable }
                }
            }
            return .success
        } catch {
            return .failed(pendingDeletions: deleted)
        }
    }

    private func replaceNames(_ current: [String: String]) -> Bool {
        names.withLock { cached in
            let changed = cached != current
            cached = current
            return changed
        }
    }

    public func getWalletName(wallet: WalletSnapshot) -> String? {
        names.withLock { $0[wallet.id] }
    }

    public func getAccountName(walletId: String, account: WalletAccount) -> String? {
        names.withLock { $0[Self.itemKey(walletId, account)] }
    }

    public struct LegacyNameMigrationRequired: Error {}

    @concurrent
    func rename(_ wallet: WalletSnapshot, account: WalletAccount? = nil, to name: String?,
                beforeWrite: @Sendable () throws -> Void) async throws {
        guard !readOnly else { throw Defaults.StorageError.unavailable }
        let key = account.map { Self.itemKey(wallet.id, $0) } ?? wallet.id
        var storageChanged = false
        var cacheChanged = false
        defer {
            if storageChanged { postChange() }
            else if cacheChanged { WalletStoreSync.postLocalChange(.walletDisplayNamesChanged) }
        }
        try preferences.withStorage { storage in
            var saved = Defaults.readNames(from: storage)
            defer { cacheChanged = replaceNames(saved) }
            if preferences.mayImportLegacyNames(from: storage) {
                if preferences.requiresLegacyOwner { throw LegacyNameMigrationRequired() }
                throw Defaults.StorageError.unavailable
            }
            let value = name.flatMap { $0.isEmpty ? nil : $0 }
            try Task.checkCancellation()
            try beforeWrite()
            guard value != saved[key] else { return }
            var updated = saved
            updated[key] = value
            try Defaults.writeNames(updated, to: storage)
            saved = updated
            storageChanged = true
        }
    }

    private static func itemKey(_ id: String, _ account: WalletAccount) -> String {
        "\(id)-\(account.coin.rawValue)-\(account.derivationPath)"
    }

    static func isAccountKey(_ key: String, for walletID: String) -> Bool {
        let prefix = walletID + "-"
        guard key.hasPrefix(prefix) else { return false }
        let fields = key.dropFirst(prefix.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, let rawCoin = UInt32(fields[0]) else { return false }
        return fields[0] == String(rawCoin) && !fields[1].isEmpty && fields[1].utf8.count <= 1_024
    }
}

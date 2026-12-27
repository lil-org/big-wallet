import Foundation
import Synchronization
import WalletDomain
import XCTest
@testable import WalletAuthority

@MainActor
final class WalletsMetadataServiceTests: XCTestCase {
    func testRefreshCoalescesConcurrentRequestsAndReadsAgainAfterAnInFlightNotification() async throws {
        let entered = expectation(description: "First read captured the old names")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let storage = MetadataPreferenceStorage()
        storage.set(["wallet": "Old"], forKey: "walletsAndAccountsNames")
        let captured = Mutex(false)
        storage.beforeNameRead = {
            if captured.withLock({ value in defer { value = true }; return !value }) {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let metadata = WalletsMetadataService(storage: storage)
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
        let first = metadata.refresh()
        await fulfillment(of: [entered], timeout: 2)
        storage.set(["wallet": "New"], forKey: "walletsAndAccountsNames")
        for _ in 0..<20 { metadata.refresh() }
        let reloaded = Task { await metadata.reload() }
        release.signal()
        await first.value
        await reloaded.value
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "New")
        XCTAssertFalse(metadata.namesReadPending)
        XCTAssertLessThanOrEqual(storage.synchronizations, 3)
    }

    func testFailedRefreshStopsReportingPendingAndCanBeExplicitlyRetried() async {
        for readOnly in [true, false] {
            let storage = MetadataPreferenceStorage()
            let attempts = readOnly ? 1 : 2
            storage.onSynchronize = { _ in false }
            let metadata = WalletsMetadataService(preferences: Defaults(storage: storage), readOnly: readOnly)
            await metadata.reload()
            XCTAssertEqual(storage.synchronizations, attempts)
            XCTAssertFalse(metadata.namesReadPending)
            storage.set(["wallet": "Recovered"], forKey: "walletsAndAccountsNames")
            storage.onSynchronize = { _ in true }
            await metadata.reload()
            XCTAssertEqual(metadata.getWalletName(wallet: .init(id: "wallet", isMnemonic: true, accounts: [])), "Recovered")
            XCTAssertEqual(storage.synchronizations, attempts + 1)
            XCTAssertFalse(metadata.namesReadPending)
        }
    }

    func testConcurrentReviewReadsShareOneRefreshAndLaterReadsObserveChanges() async {
        let storage = MetadataPreferenceStorage()
        let entered = expectation(description: "First review read is pending")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = Mutex(0)
        storage.beforeNameRead = {
            let first = reads.withLock { $0 += 1; return $0 == 1 }
            if first {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let metadata = WalletsMetadataService(storage: storage)
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
        storage.set(["wallet": "Original"], forKey: "walletsAndAccountsNames")
        let first = metadata.refreshIfNeeded()
        await fulfillment(of: [entered], timeout: 2)
        for _ in 0..<20 { metadata.refreshIfNeeded() }
        release.signal()
        await first.value
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Original")
        XCTAssertEqual(storage.synchronizations, 1)

        storage.set(["wallet": "Renamed"], forKey: "walletsAndAccountsNames")
        await metadata.refreshIfNeeded().value
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Renamed")
        XCTAssertEqual(storage.synchronizations, 2)
    }

    func testMigrationCopiesOnlyNamesAndLeavesUnrelatedPreferencesAlone() throws {
        let storage = MetadataPreferenceStorage()
        storage.set(7, forKey: "reviewRequestsGoodMomentsCount")
        let owner = Defaults(storage: storage, migration: .owner {
            ["walletsAndAccountsNames": ["wallet": "Savings"],
             "reviewRequestsGoodMomentsCount": 10, "latestReviewRequestDate": Date()]
        })
        try owner.withStorage { _ in }
        XCTAssertEqual(Defaults.readNames(from: storage), ["wallet": "Savings"])
        XCTAssertEqual(storage.object(forKey: "reviewRequestsGoodMomentsCount") as? Int, 7)
        XCTAssertNil(storage.object(forKey: "latestReviewRequestDate"))
    }

    func testLegacyNamesMustBeMigratedBeforeRenamingAndSharedNamesWinTheMigration() async throws {
        let storage = MetadataPreferenceStorage()
        storage.set(["shared": "Newer"], forKey: "walletsAndAccountsNames")
        let helper = WalletsMetadataService(preferences: Defaults(storage: storage, migration: .observer))
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
        do {
            try await helper.rename(wallet, to: "Replacement") {}
            XCTFail("A name changed before legacy preferences were imported")
        } catch is WalletsMetadataService.LegacyNameMigrationRequired {}
        await helper.reload()
        XCTAssertFalse(helper.namesReadPending)
        let owner = Defaults(storage: storage, migration: .owner {
            ["walletsAndAccountsNames": ["wallet": "Legacy", "shared": "Older"]]
        })
        try owner.withStorage { _ in }
        await helper.reload()
        XCTAssertEqual(helper.getWalletName(wallet: wallet), "Legacy")
        XCTAssertEqual(Defaults.readNames(from: storage)["shared"], "Newer")
        try await helper.rename(wallet, to: "Updated") {}
        XCTAssertEqual(helper.getWalletName(wallet: wallet), "Updated")
    }

    func testOwnerReadFailureReportsUnavailableRatherThanAskingToOpenAnotherApp() async throws {
        let metadata = WalletsMetadataService(preferences: Defaults(storage: MetadataPreferenceStorage(), migration: .owner { nil }))
        do {
            try await metadata.rename(.init(id: "wallet", isMnemonic: true, accounts: []), to: "New name") {}
            XCTFail("Renamed before the main app could read its legacy preferences")
        } catch Defaults.StorageError.unavailable {}
    }

    func testMigrationFailureRollsBackBeforeRetrying() throws {
        let storage = MetadataPreferenceStorage()
        storage.set(["wallet": "Shared"], forKey: "walletsAndAccountsNames")
        storage.onSynchronize = { $0 != 2 }
        let defaults = Defaults(storage: storage, migration: .owner {
            ["walletsAndAccountsNames": ["legacy": "Legacy"]]
        })
        try defaults.withStorage { current in
            XCTAssertEqual(Defaults.readNames(from: current), ["wallet": "Shared"])
            XCTAssertTrue(defaults.mayImportLegacyNames(from: current))
        }
        try defaults.withStorage { current in
            XCTAssertEqual(Defaults.readNames(from: current), ["wallet": "Shared", "legacy": "Legacy"])
            XCTAssertFalse(defaults.mayImportLegacyNames(from: current))
        }
    }

    func testFailedRenamePreservesStoredAndCachedNames() async throws {
        let storage = MetadataPreferenceStorage()
        let original = ["wallet": "Savings", "sibling": "Daily"]
        storage.set(original, forKey: "walletsAndAccountsNames")
        let metadata = WalletsMetadataService(storage: storage) {
            XCTFail("Failed rename announced a saved name")
        }
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
        await metadata.reload()
        let failedWrite = storage.synchronizations + 2
        storage.onSynchronize = { $0 != failedWrite }

        do {
            try await metadata.rename(wallet, to: "Replacement") {}
            XCTFail("Rename succeeded despite a failed write")
        } catch Defaults.StorageError.unavailable {}

        XCTAssertEqual(Defaults.readNames(from: storage), original)
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Savings")
    }

    func testRefreshPreservesOrphanAndDisabledNames() async {
        let storage = MetadataPreferenceStorage()
        let expected = ["wallet": "Current", "wallet-60-m/44'/60'/0'/0/8": "Disabled account",
                        "orphan": "Old", "orphan-60-m/0": "Old account"]
        storage.set(expected, forKey: "walletsAndAccountsNames")
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage))
        await metadata.reload()
        XCTAssertEqual(Defaults.readNames(from: storage), expected)
        XCTAssertEqual(storage.synchronizations, 1)
        XCTAssertEqual(metadata.getWalletName(wallet: .init(id: "wallet", isMnemonic: true, accounts: [])), "Current")
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testDeletionRemovesOnlyThatWalletNames() async {
        let storage = MetadataPreferenceStorage()
        let expected = ["wallet-sibling": "Current", "wallet-sibling-60-m/0": "Disabled sibling account",
                        "orphan": "Unrelated orphan"]
        let original = expected.merging(["wallet": "Deleted wallet", "wallet-60-m/0": "Account",
                                        "wallet-397-m/44'/397'/0'": "Disabled account"]) { $1 }
        storage.set(original, forKey: "walletsAndAccountsNames")
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage))

        await metadata.removeNames(forDeletedWalletID: "wallet").value

        XCTAssertEqual(Defaults.readNames(from: storage), expected)
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testFailedDeletionWriteRetriesOnlyConfirmedNames() async {
        for failure in 1...4 {
            let storage = MetadataPreferenceStorage()
            let notifications = Mutex(0)
            let metadata = WalletsMetadataService(storage: storage) {
                notifications.withLock { $0 += 1 }
            }
            let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
            let retained = ["wallet": "Updated", "wallet-60-m/1": "Disabled", "unavailable": "Unreadable"]
            storage.set(retained.merging(["deleted": "Orphan", "deleted-60-m/0": "Old account"]) { $1 },
                        forKey: "walletsAndAccountsNames")
            storage.onSynchronize = { $0 != failure }
            await metadata.removeNames(forDeletedWalletID: "deleted").value
            XCTAssertEqual(Defaults.readNames(from: storage), retained)
            XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Updated")
            XCTAssertEqual(notifications.withLock { $0 }, 1)
            XCTAssertFalse(metadata.namesReadPending)
        }
    }

    func testPendingDeletionSurvivesRestartAndReadOnlyPopup() async {
        let storage = MetadataPreferenceStorage()
        let oldNames = ["kept": "Kept", "deleted": "Old"]
        storage.set(oldNames, forKey: "walletsAndAccountsNames")
        storage.onSynchronize = { $0 <= 2 }
        let service = WalletsMetadataService(storage: storage)
        await service.removeNames(forDeletedWalletID: "deleted").value
        XCTAssertEqual(Defaults.readNames(from: storage), oldNames)
        XCTAssertFalse(service.namesReadPending)
        storage.onSynchronize = { _ in true }
        let popup = WalletsMetadataService(preferences: Defaults(storage: storage), readOnly: true)
        await popup.reload()
        XCTAssertEqual(Defaults.readNames(from: storage), oldNames)
        await WalletsMetadataService(storage: storage).reload()
        XCTAssertEqual(Defaults.readNames(from: storage), ["kept": "Kept"])
        XCTAssertNil(storage.object(forKey: "pendingWalletNameDeletions"))
    }

    func testFailedInitialReadRetriesBeforeRestoringPendingDeletions() async {
        let storage = MetadataPreferenceStorage()
        storage.set(["deleted": "Old", "deleted-60-m/0": "Old account", "kept": "Kept"], forKey: "walletsAndAccountsNames")
        storage.set(["deleted"], forKey: "pendingWalletNameDeletions")
        storage.onSynchronize = { $0 != 1 }
        let changes = LockedTestValue(0)
        let metadata = WalletsMetadataService(storage: storage) { changes.increment() }

        await metadata.reload()

        XCTAssertEqual(Defaults.readNames(from: storage), ["kept": "Kept"])
        XCTAssertNil(storage.object(forKey: "pendingWalletNameDeletions"))
        XCTAssertEqual(metadata.getWalletName(wallet: .init(id: "kept", isMnemonic: true, accounts: [])), "Kept")
        XCTAssertEqual(changes.value, 1)
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testRestoredDeletionRetriesOnceAndLeavesPersistentFailuresForTheNextRefresh() async {
        for failures in [1, 2] {
            let storage = MetadataPreferenceStorage()
            let original = ["deleted": "Old", "deleted-60-m/0": "Old account", "kept": "Kept"]
            storage.set(original, forKey: "walletsAndAccountsNames")
            storage.set(["deleted"], forKey: "pendingWalletNameDeletions")
            let attempts = LockedTestValue(0)
            storage.onSynchronize = { [weak storage] _ in
                guard let storage, storage.object(forKey: "pendingWalletNameDeletions") != nil,
                      Defaults.readNames(from: storage)["deleted"] == nil else { return true }
                return attempts.increment() > failures
            }
            let changes = LockedTestValue(0)
            let metadata = WalletsMetadataService(storage: storage) { changes.increment() }
            await metadata.reload()

            XCTAssertEqual(attempts.value, 2)
            XCTAssertFalse(metadata.namesReadPending)
            if failures == 2 {
                XCTAssertEqual(Defaults.readNames(from: storage), original)
                XCTAssertEqual(storage.object(forKey: "pendingWalletNameDeletions") as? [String], ["deleted"])
                XCTAssertEqual(changes.value, 0)
                await metadata.reload()
            }
            XCTAssertEqual(Defaults.readNames(from: storage), ["kept": "Kept"])
            XCTAssertNil(storage.object(forKey: "pendingWalletNameDeletions"))
            XCTAssertEqual(changes.value, 1)
        }
    }

    func testDeletedNamesAreNotRestoredByDelayedLegacyImport() async {
        let storage = MetadataPreferenceStorage()
        let observer = WalletsMetadataService(preferences: Defaults(storage: storage, migration: .observer))
        await observer.removeNames(forDeletedWalletID: "deleted").value
        let owner = Defaults(storage: storage, migration: .owner {
            ["walletsAndAccountsNames": ["deleted": "Legacy", "kept": "Keep"]]
        })
        await WalletsMetadataService(preferences: owner).reload()
        XCTAssertEqual(Defaults.readNames(from: storage), ["kept": "Keep"])
    }

    func testOwnerClearsOnlyShippedMailboxShapesWithMatchingIntegerIDs() throws {
        let storage = MetadataPreferenceStorage()
        let configuration: [String: Any] = ["provider": "ethereum", "chainId": "0x1", "results": ["0x1234"]]
        let recognized: [String: Any] = [
            "initiatedRequests": [10, 11],
            "10": ["id": 10, "name": "signMessage", "provider": "solana", "result": "signature"],
            "11": ["id": 11, "name": "requestAccounts", "provider": "ethereum", "error": "Rejected", "errorCode": 4001],
            "12": configuration.merging(["id": 12, "name": "requestAccounts", "configurationToStore": configuration]) { $1 },
            "13": ["id": 13, "name": "switchAccount", "provider": "multiple", "bodies": [configuration],
                   "providersToDisconnect": ["solana"], "configurationToStore": [configuration]],
            "14": ["id": 14, "name": "justShowApp"],
        ]
        let unrelated: [String: Any] = [
            "01": ["id": 1, "name": "justShowApp"],
            "1": ["id": true, "name": "justShowApp"],
            "2": ["id": 3, "name": "signTransaction", "provider": "ethereum", "result": "different id"],
            "3": ["id": 3, "name": "other", "provider": "ethereum", "result": "different method"],
            "4": ["id": 4, "name": "signMessage", "provider": "solana", "result": 12],
            "5": ["id": 5, "name": "justShowApp", "unrelated": true],
            "6": ["id": 6, "name": "requestAccounts", "provider": "ethereum", "chainId": "0x1", "results": ["0x1"]],
            "7": ["id": 7, "name": "signMessage", "provider": "ethereum", "error": "failed", "unknown": true],
            "8": "unrelated",
            "customEthereumNetworks": Data([1]),
        ]
        for (key, value) in recognized.merging(unrelated, uniquingKeysWith: { $1 }) { storage.set(value, forKey: key) }
        try Defaults(storage: storage, migration: .observer).withStorage { _ in }
        for key in recognized.keys { XCTAssertNotNil(storage.object(forKey: key)) }
        try Defaults(storage: storage, migration: .owner { [:] }).withStorage { _ in }
        for key in recognized.keys { XCTAssertNil(storage.object(forKey: key), key) }
        storage.set([true], forKey: "initiatedRequests")
        try Defaults(storage: storage, migration: .owner { [:] }).withStorage { _ in }
        XCTAssertNotNil(storage.object(forKey: "initiatedRequests"))
        for key in unrelated.keys { XCTAssertNotNil(storage.object(forKey: key), key) }
    }

    func testCleanupPublishesItsCacheBeforeAReentrantRefresh() async {
        let storage = MetadataPreferenceStorage()
        let service = Mutex<WalletsMetadataService?>(nil)
        defer { service.withLock { $0 = nil } }
        let wallet = WalletSnapshot(id: "wallet", isMnemonic: true, accounts: [])
        let deleted = WalletSnapshot(id: "deleted", isMnemonic: true, accounts: [])
        let notifications = Mutex(0)
        let metadata = WalletsMetadataService(storage: storage) {
            guard let metadata = service.withLock({ $0 }) else { return XCTFail("Missing metadata service") }
            notifications.withLock { $0 += 1 }
            XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Current")
            XCTAssertNil(metadata.getWalletName(wallet: deleted))
            storage.set(["wallet": "Newer"], forKey: "walletsAndAccountsNames")
            metadata.refresh()
        }
        service.withLock { $0 = metadata }
        storage.set(["wallet": "Current", "deleted": "Orphan"], forKey: "walletsAndAccountsNames")
        await metadata.reload()

        await metadata.removeNames(forDeletedWalletID: "deleted").value

        XCTAssertEqual(notifications.withLock { $0 }, 1)
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Newer")
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testDeletionsQueuedDuringARefreshAreAllApplied() async {
        let storage = MetadataPreferenceStorage()
        let expected = ["wallet": "Current", "first": "First deletion", "second": "Second deletion"]
        storage.set(expected, forKey: "walletsAndAccountsNames")
        let entered = expectation(description: "Name refresh started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let firstRead = Mutex(true)
        storage.beforeNameRead = {
            if firstRead.withLock({ value in defer { value = false }; return value }) {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let metadata = WalletsMetadataService(storage: storage)
        let refresh = metadata.refresh()
        await fulfillment(of: [entered], timeout: 2)
        metadata.removeNames(forDeletedWalletID: "first")
        metadata.removeNames(forDeletedWalletID: "second")
        release.signal()
        await refresh.value

        XCTAssertEqual(Defaults.readNames(from: storage), ["wallet": "Current"])
        XCTAssertEqual(metadata.getWalletName(wallet: .init(id: "wallet", isMnemonic: true, accounts: [])), "Current")
        XCTAssertFalse(metadata.namesReadPending)
    }
}

final class MetadataPreferenceStorage: SharedPreferenceStorage, @unchecked Sendable {
    private struct State {
        var values = [String: Any]()
        var synchronizations = 0
        var onSynchronize: @Sendable (Int) -> Bool = { _ in true }
        var beforeNameRead: @Sendable () -> Void = {}
    }
    private let lock = NSLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    var synchronizations: Int { withState { $0.synchronizations } }
    var onSynchronize: @Sendable (Int) -> Bool {
        get { withState { $0.onSynchronize } }
        set { withState { $0.onSynchronize = newValue } }
    }
    var beforeNameRead: @Sendable () -> Void {
        get { withState { $0.beforeNameRead } }
        set { withState { $0.beforeNameRead = newValue } }
    }

    func object(forKey key: String) -> Any? {
        let value = withState { $0.values[key] }
        if key == "walletsAndAccountsNames" { beforeNameRead() }
        return value
    }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func dictionaryRepresentation() -> [String: Any] { withState { $0.values } }
    func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { withState { $0.values[key] = value } }
    func removeObject(forKey key: String) { withState { $0.values.removeValue(forKey: key) } }
    func synchronize() -> Bool {
        let count = withState { $0.synchronizations += 1; return $0.synchronizations }
        return onSynchronize(count)
    }
}

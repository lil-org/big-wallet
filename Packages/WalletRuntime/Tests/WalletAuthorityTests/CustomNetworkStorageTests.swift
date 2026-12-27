import WalletDomain
// ∅ 2026 lil org

import CoreFoundation
import Foundation
import Synchronization
import XCTest
@testable import WalletAuthority
import WalletRuntimeTestSupport

final class CustomNetworkStorageTests: XCTestCase {

    func testGrantLocksTheReviewedNetworkAndRejectsItsSameIDReplacement() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: file) }
        let owner = AuthorityFileLock(fileURL: file)
        let competing = AuthorityFileLock(fileURL: file)
        let stored = customNetwork(chainId: 64_240, rpcURLs: ["https://original.example"])
        XCTAssertEqual(SharedDefaults.insertNetwork(stored, to: defaults), .inserted)
        let reviewed = try XCTUnwrap(loadedSnapshot(from: defaults).entriesByChainId[64_240]?.resolvedNetwork.network)
        let lease = try XCTUnwrap(SharedDefaults.acquireCustomNetwork(reviewed, from: defaults, lock: owner))
        XCTAssertTrue(lease.isValid)
        XCTAssertFalse(try competing.tryAcquire())
        lease.release()
        XCTAssertFalse(lease.isValid)
        XCTAssertTrue(try competing.tryAcquire())
        let replacement = customNetwork(chainId: 64_240, rpcURLs: ["https://replacement.example"])
        defaults.set(try JSONEncoder().encode([replacement]), forKey: SharedDefaults.customEthereumNetworksKey)
        competing.release()
        XCTAssertNil(try SharedDefaults.acquireCustomNetwork(reviewed, from: defaults, lock: owner))
        XCTAssertTrue(try competing.tryAcquire())
        competing.release()
    }

    func testCancelledRepairReconcilesWhileGrantHoldsTheNetworkLease() async throws {
        let (defaults, suite) = makeDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = AuthorityFileLock(fileURL: root.appendingPathComponent(".custom-ethereum-networks.lock"))
        let checks = LockedTestValue(0)
        let store = ExtensionRequestFileStore(containerURL: root, dependencies: .init(
            messages: .testingEnglish,
            customNetworkArchiveWasCleared: {
                checks.increment()
                return try SharedDefaults.customNetworkArchiveWasCleared(in: defaults, crossProcessLock: lock)
            },
            customNetworksDidReset: { XCTFail("A cancelled repair must preserve the selected chain") }
        ))
        let archive = try archiveWithMalformedNetwork(includingValidNetwork: true)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        let repair = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, crossProcessLock: lock, validateAccess: {}))
        let task = Task {
            try store.performCustomNetworkRecovery { beforeReset in
                try SharedDefaults.recoverCustomNetworks(repair, in: defaults, crossProcessLock: lock, beforeReset: {
                    try beforeReset()
                    withUnsafeCurrentTask { $0?.cancel() }
                }, validateAccess: {})
            }
        }
        do {
            try await task.value
            XCTFail("Expected cancellation after recording the pending reset")
        } catch is CancellationError {}

        guard case .corrupt(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults, crossProcessLock: lock)
        else { return XCTFail("Expected a recoverable custom network") }
        let network = try XCTUnwrap(snapshot.entriesByChainId[64_240]?.resolvedNetwork.network)
        let lease = try XCTUnwrap(SharedDefaults.acquireCustomNetwork(network, from: defaults, lock: lock))
        defer { lease.release() }
        for _ in 0..<2 {
            guard case .snapshot = store.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil,
                                                               includeNonceEpoch: false)
            else { return XCTFail("The grant must be able to reconcile the pending reset while holding its route") }
        }
        XCTAssertEqual(checks.value, 1)
        XCTAssertTrue(lease.isValid)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        try assertRecoveryBackup(in: defaults, recovery: repair, archive: archive)
    }

    func testNativeCurrencyDecimalsSurvivePersistenceAndResolution() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var network = customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"])
        network.nativeCurrency.decimals = 6
        XCTAssertEqual(SharedDefaults.insertNetwork(network, to: defaults), .inserted)
        XCTAssertEqual(try storedNetworks(in: defaults).first?.nativeCurrency.decimals, 6)
        let snapshot = try loadedSnapshot(from: defaults)
        let resolver = NetworkResolver(catalog: nil, catalogOwnedChainIds: [], customSnapshot: { snapshot })
        XCTAssertEqual(resolver.network(chainId: 64_240)?.nativeCurrencyDecimals, 6)
    }

    func testInvalidCurrencyDecimalsCannotBeAdmittedOrStored() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let valid = customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"])
        XCTAssertEqual(SharedDefaults.insertNetwork(valid, to: defaults), .inserted)
        let original = defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)
        for decimals in [-1, 256, Int.max] {
            var invalid = customNetwork(chainId: 64_241, rpcURLs: ["https://invalid.example"])
            invalid.nativeCurrency.decimals = decimals
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(invalid)) as? [String: Any])
            XCTAssertNil(EthereumNetworkFromDapp.from(object))
            XCTAssertEqual(SharedDefaults.insertNetwork(invalid, to: defaults), .unavailable)
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
            XCTAssertEqual(CustomNetworkSnapshot(records: [valid, invalid]).orderedEntries.map(\.chainId), [64_240])
            let archive = try JSONEncoder().encode([valid, invalid])
            defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
            guard case .corrupt(let recovered) = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
                return XCTFail("Invalid records must preserve the archive's repair status")
            }
            XCTAssertEqual(recovered.orderedEntries.map(\.chainId), [64_240])
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
            defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        }
    }



    func testUnreadableArchiveFailsClosedWithoutRepair() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let corruptArchive = Data([0x7b])
        defaults.set(corruptArchive, forKey: SharedDefaults.customEthereumNetworksKey)

        guard case .corrupt = SharedDefaults.loadCustomNetworkSnapshotResult(
            from: defaults
        ) else {
            return XCTFail("Expected a corrupt snapshot load")
        }
        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"]),
                to: defaults
            ),
            .repairRequired
        )
        XCTAssertEqual(
            defaults.data(forKey: SharedDefaults.customEthereumNetworksKey),
            corruptArchive
        )
        XCTAssertEqual(
            Set(defaults.persistentDomain(forName: suiteName)?.keys.map { $0 } ?? []),
            [SharedDefaults.customEthereumNetworksKey]
        )
    }

    func testSnapshotLoadReportsSynchronizationFailure() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        guard case .unavailable = SharedDefaults.loadCustomNetworkSnapshotResult(
            from: defaults,
            synchronizeDefaults: { _ in false }
        ) else {
            return XCTFail("Expected an unavailable snapshot load")
        }
    }

    func testExplicitRecoveryPreservesCorruptValuesAndAllowsAddingNetworksAgain() throws {
        let originals: [Any] = [Data([0x7b]), "not a network archive", ["broken": [1, 2, 3]]]
        for original in originals {
            let (defaults, suiteName) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
            defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
            defaults.set("https://old.example", forKey: overrideKey)
            defaults.set("unchanged", forKey: "otherPreference")
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            XCTAssertNil(defaults.object(forKey: recovery.backupKey))

            try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

            try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original,
                overrides: [overrideKey: "https://old.example"])
            XCTAssertTrue(try storedNetworks(in: defaults).isEmpty)
            XCTAssertNil(defaults.object(forKey: overrideKey))
            XCTAssertEqual(defaults.string(forKey: "otherPreference"), "unchanged")
            let network = customNetwork(chainId: 64_240, rpcURLs: ["https://new.example"])
            XCTAssertEqual(SharedDefaults.insertNetwork(network, to: defaults), .inserted)
            XCTAssertEqual(try loadedSnapshot(from: defaults).entriesByChainId[64_240]?.rpcURL.absoluteString,
                "https://new.example")
            XCTAssertNil(defaults.object(forKey: overrideKey))
            try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original,
                overrides: [overrideKey: "https://old.example"])
        }
    }

    func testRecoveryDoesNotOfferOrChangeHealthyAndMissingArchives() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertNil(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        XCTAssertEqual(SharedDefaults.insertNetwork(customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"]),
            to: defaults), .inserted)
        let original = defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)
        XCTAssertNil(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
    }

    func testRecoveryRejectsArchiveChangesSinceConfirmationWasPrepared() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let healthy = try JSONEncoder().encode([customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"])])
        let replacements: [Any?] = [healthy, Data([0x5b]), "different corruption", nil]
        for replacement in replacements {
            defaults.set(Data([0x7b]), forKey: SharedDefaults.customEthereumNetworksKey)
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            defaults.set(replacement, forKey: SharedDefaults.customEthereumNetworksKey)
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})) {
                guard case CustomNetworkRecoveryError.changed = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertNil(defaults.object(forKey: recovery.backupKey))
            XCTAssertTrue(NSDictionary(dictionary: ["value": defaults.object(forKey: SharedDefaults.customEthereumNetworksKey) ?? NSNull()])
                .isEqual(to: ["value": replacement ?? NSNull()]))
        }
    }

    func testRecoveryRejectsOverrideChangesSinceConfirmationWasPrepared() throws {
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let orphanKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_242)
        let invalidChainKey = "customEthereumNetworkNode_unparseable"
        let originalOverrides: [String: Any] = [overrideKey: "https://old.example", invalidChainKey: Data([1, 2, 3])]
        let replacements: [[String: Any]] = [
            [overrideKey: "https://changed.example", invalidChainKey: Data([1, 2, 3])],
            [invalidChainKey: Data([1, 2, 3])],
            [overrideKey: "https://old.example", invalidChainKey: Data([1, 2, 3]), orphanKey: "https://orphan.example"],
            [overrideKey: "https://old.example", invalidChainKey: Data([4, 5, 6])],
        ]
        for replacement in replacements {
            let (defaults, suiteName) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let original = try archiveWithMalformedNetwork(includingValidNetwork: true)
            defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
            for (key, value) in originalOverrides { defaults.set(value, forKey: key) }
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            for key in originalOverrides.keys { defaults.removeObject(forKey: key) }
            for (key, value) in replacement { defaults.set(value, forKey: key) }

            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})) {
                guard case CustomNetworkRecoveryError.changed = $0 else { return XCTFail("Unexpected error: \($0)") }
            }

            XCTAssertNil(defaults.object(forKey: recovery.backupKey))
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
            let currentOverrides = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("customEthereumNetworkNode_") }
            XCTAssertTrue(NSDictionary(dictionary: currentOverrides).isEqual(to: replacement))
        }
    }

    func testRecoveryRejectsNestedNumericTypeChangesInArchiveAndOverrides() throws {
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let numbers = [NSNumber(value: 1), NSNumber(value: 1.0), NSNumber(value: true)]
        for key in [SharedDefaults.customEthereumNetworksKey, overrideKey] {
            for (originalIndex, original) in numbers.enumerated() {
                for (replacementIndex, replacement) in numbers.enumerated() where originalIndex != replacementIndex {
                    let (defaults, suiteName) = makeDefaults()
                    defer { defaults.removePersistentDomain(forName: suiteName) }
                    let archive = Data([0x7b])
                    defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
                    defaults.set(["nested": [["value": original]]], forKey: key)
                    let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
                    defaults.removeObject(forKey: key)
                    defaults.set(["nested": [["value": replacement]]], forKey: key)
                    XCTAssertTrue(defaults.synchronize())

                    XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})) {
                        guard case CustomNetworkRecoveryError.changed = $0 else { return XCTFail("Unexpected error: \($0)") }
                    }

                    XCTAssertNil(defaults.object(forKey: recovery.backupKey))
                    let current = try XCTUnwrap(defaults.object(forKey: key) as? [String: [[String: NSNumber]]])
                    let number = try XCTUnwrap(current["nested"]?.first?["value"])
                    XCTAssertEqual(CFGetTypeID(number), CFGetTypeID(replacement))
                    XCTAssertEqual(["f", "d"].contains(String(cString: number.objCType)),
                        ["f", "d"].contains(String(cString: replacement.objCType)))
                    if key == overrideKey {
                        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
                    }
                }
            }
        }
    }

    func testRecoveryAcceptsEquivalentReorderedPropertyLists() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let date = Date(timeIntervalSinceReferenceDate: 12_345.678901234)
        let original: [String: Any] = [
            "integer": NSNumber(value: Int8(7)), "real": NSNumber(value: Float(1.5)),
            "nested": [Data([1, 2, 3]), "unchanged", date, NSNumber(value: true), NSNumber(value: Double.nan)],
        ]
        let reordered = NSMutableDictionary()
        reordered["nested"] = original["nested"]
        reordered["real"] = NSNumber(value: Double(1.5))
        reordered["integer"] = NSNumber(value: Int64(7))
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set(original, forKey: overrideKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        defaults.set(reordered, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set(reordered, forKey: overrideKey)

        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), Data("[]".utf8))
        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: reordered, overrides: [overrideKey: reordered])
    }

    func testRecoveryBackupPreservesLivePropertyListTypes() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let numbers = [NSNumber(value: 1), NSNumber(value: 1.0), NSNumber(value: true)]
        let date = Date(timeIntervalSinceReferenceDate: 12_345.678901234)
        let original: [String: Any] = ["numbers": numbers, "data": Data([0, 1, 255]), "string": "unchanged", "date": date]
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set(original, forKey: overrideKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))

        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

        let backup = try XCTUnwrap(defaults.data(forKey: recovery.backupKey))
        let snapshot = try XCTUnwrap(PropertyListSerialization.propertyList(from: backup, format: nil) as? [String: Any])
        let archive = try XCTUnwrap(snapshot["archive"] as? [String: Any])
        let overrides = try XCTUnwrap(snapshot["nodeOverrides"] as? [String: Any])
        let restoredOverride = try XCTUnwrap(overrides[overrideKey] as? [String: Any])
        for value in [archive, restoredOverride] {
            let restored = try XCTUnwrap(value["numbers"] as? [NSNumber])
            XCTAssertEqual(restored.count, 3)
            XCTAssertEqual(CFGetTypeID(restored[0]), CFNumberGetTypeID())
            XCTAssertFalse(["f", "d"].contains(String(cString: restored[0].objCType)))
            XCTAssertEqual(restored[0].intValue, 1)
            XCTAssertEqual(CFGetTypeID(restored[1]), CFNumberGetTypeID())
            XCTAssertTrue(["f", "d"].contains(String(cString: restored[1].objCType)))
            XCTAssertEqual(restored[1].doubleValue, 1.0)
            XCTAssertEqual(CFGetTypeID(restored[2]), CFBooleanGetTypeID())
            XCTAssertTrue(restored[2].boolValue)
            XCTAssertEqual(value["data"] as? Data, original["data"] as? Data)
            XCTAssertEqual(value["string"] as? String, "unchanged")
            XCTAssertEqual(value["date"] as? Date, date)
        }
    }

    func testRecoveryRequiresAccessBeforePreparingAndBeforeReplacingArchive() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = Data([0x7b])
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        XCTAssertThrowsError(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults) {
            throw WalletCredentialError.authorizationUnavailable
        })
        for deniedValidation in 1...3 {
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            var validations = 0
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {
                validations += 1
                if validations == deniedValidation { throw WalletCredentialError.authorizationUnavailable }
            })) {
                guard case WalletCredentialError.authorizationUnavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertEqual(validations, deniedValidation)
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
            if deniedValidation >= 2 {
                try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original)
            } else {
                XCTAssertNil(defaults.object(forKey: recovery.backupKey))
            }
        }
    }

    func testRecoveryPreservesArchiveAcrossSynchronizationFailures() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let originals = [Data([0x7b]), try archiveWithMalformedNetwork(includingValidNetwork: true),
                         try archiveWithMalformedNetwork(includingValidNetwork: false)]
        for original in originals {
            defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
            XCTAssertThrowsError(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults,
                synchronizeDefaults: { _ in false }, validateAccess: {}))
            for failedSynchronization in 1...3 {
                let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
                var synchronizations = 0
                XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults,
                    synchronizeDefaults: { storage in
                        synchronizations += 1
                        if synchronizations == failedSynchronization { return false }
                        return storage.synchronize()
                    }, validateAccess: {})) {
                    guard case CustomNetworkRecoveryError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
                }
                XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
                if failedSynchronization > 1 {
                    try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original)
                }
            }
        }
    }

    func testRepeatedRecoveryRetiresSupersededBackupOnlyAfterReset() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = Data([0x7b])
        defaults.set(first, forKey: SharedDefaults.customEthereumNetworksKey)
        let initial = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        try SharedDefaults.recoverCustomNetworks(initial, in: defaults, validateAccess: {})
        let second = Data([0x5b])
        defaults.set(second, forKey: SharedDefaults.customEthereumNetworksKey)
        let next = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        XCTAssertNotEqual(initial.backupKey, next.backupKey)
        for _ in 0..<3 {
            let retry = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            XCTAssertEqual(retry.backupKey, next.backupKey)
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(retry, in: defaults,
                beforeReset: { throw CustomNetworkRecoveryError.unavailable }, validateAccess: {}))
            try assertRecoveryBackup(in: defaults, recovery: initial, archive: first)
            try assertRecoveryBackup(in: defaults, recovery: retry, archive: second)
        }
        try SharedDefaults.recoverCustomNetworks(next, in: defaults, validateAccess: {})
        XCTAssertNil(defaults.object(forKey: initial.backupKey))
        try assertRecoveryBackup(in: defaults, recovery: next, archive: second)
        defaults.set(second, forKey: SharedDefaults.customEthereumNetworksKey)
        let repeatRepair = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        XCTAssertEqual(repeatRepair.backupKey, next.backupKey)
    }

    func testInterruptedCleanupProtectsLastBackupDuringAnotherRepair() throws {
        for hasOlderBackup in [false, true] {
            let (defaults, suiteName) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let key = SharedDefaults.customEthereumNetworksKey
            if hasOlderBackup {
                defaults.set(Data([0x7b]), forKey: key)
                let older = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
                try SharedDefaults.recoverCustomNetworks(older, in: defaults, validateAccess: {})
            }
            let original = Data([0x5b])
            defaults.set(original, forKey: key)
            let pending = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            var beforeCleanup: [String: Any]?
            try SharedDefaults.recoverCustomNetworks(pending, in: defaults, synchronizeDefaults: { storage in
                guard storage.synchronize() else { return false }
                if beforeCleanup == nil, defaults.data(forKey: key) == Data("[]".utf8) {
                    beforeCleanup = defaults.persistentDomain(forName: suiteName)
                }
                return true
            }, validateAccess: {})

            let reopened = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
            reopened.setPersistentDomain(try XCTUnwrap(beforeCleanup), forName: suiteName)
            XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.pendingBackup), pending.backupKey)
            XCTAssertNotEqual(reopened.string(forKey: CustomNetworkRecovery.retainedBackup), pending.backupKey)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
            let owner = AuthorityFileLock(fileURL: file)
            let competing = AuthorityFileLock(fileURL: file)
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                XCTAssertTrue(try owner.tryAcquire())
                defer { owner.release() }
                XCTAssertTrue(try SharedDefaults.customNetworkArchiveWasCleared(in: reopened, crossProcessLock: competing))
                XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.pendingBackup), pending.backupKey)
                XCTAssertNotEqual(reopened.string(forKey: CustomNetworkRecovery.retainedBackup), pending.backupKey)
            }
            let replacement = Data([0x21])
            reopened.set(replacement, forKey: key)
            let next = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: reopened, validateAccess: {}))
            XCTAssertNotEqual(next.backupKey, pending.backupKey)
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(next, in: reopened,
                beforeReset: { throw CustomNetworkRecoveryError.unavailable }, validateAccess: {}))
            try assertRecoveryBackup(in: reopened, recovery: pending, archive: original)
            try assertRecoveryBackup(in: reopened, recovery: next, archive: replacement)
            let retry = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: reopened, validateAccess: {}))
            XCTAssertEqual(retry.backupKey, next.backupKey)
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(retry, in: reopened,
                synchronizeDefaults: SynchronizationController(results: [true, true, false, true]).synchronize,
                validateAccess: {}))
            XCTAssertEqual(reopened.data(forKey: key), replacement)
            XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.pendingBackup), pending.backupKey)
            try assertRecoveryBackup(in: reopened, recovery: pending, archive: original)
            try SharedDefaults.recoverCustomNetworks(retry, in: reopened, validateAccess: {})
            XCTAssertNil(reopened.object(forKey: pending.backupKey))
            XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.retainedBackup), retry.backupKey)
            try assertRecoveryBackup(in: reopened, recovery: retry, archive: replacement)
        }
    }

    func testResetReadbackRequiresTheExpectedPendingBackupBeforeCleanup() throws {
        enum Fault: CaseIterable { case staleMarker, missingMarker, replacedBackup }
        for fault in Fault.allCases {
            let (defaults, suiteName) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let key = SharedDefaults.customEthereumNetworksKey
            let marker = CustomNetworkRecovery.pendingBackup
            let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 42)
            let endpoint = "https://node.example"
            let first = Data([0x7b])
            defaults.set(first, forKey: key)
            defaults.set(endpoint, forKey: overrideKey)
            let previous = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            try SharedDefaults.recoverCustomNetworks(previous, in: defaults,
                synchronizeDefaults: SynchronizationController(results: [true, true, true, false]).synchronize,
                validateAccess: {})
            XCTAssertEqual(defaults.string(forKey: marker), previous.backupKey)

            let replacement = Data([0x5b])
            defaults.set(replacement, forKey: key)
            defaults.set(endpoint, forKey: overrideKey)
            let next = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            XCTAssertNotEqual(previous.backupKey, next.backupKey)
            var injected = false
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(next, in: defaults,
                synchronizeDefaults: { storage in
                    if !injected, storage.object(forKey: key) as? Data == Data("[]".utf8) {
                        injected = true
                        switch fault {
                        case .staleMarker: storage.set(previous.backupKey, forKey: marker)
                        case .missingMarker: storage.removeObject(forKey: marker)
                        case .replacedBackup: storage.set(previous.archive, forKey: next.backupKey)
                        }
                    }
                    return storage.synchronize()
                }, validateAccess: {})) {
                guard case CustomNetworkRecoveryError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertTrue(injected)
            let reopened = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
            XCTAssertEqual(reopened.data(forKey: key), replacement)
            XCTAssertEqual(reopened.string(forKey: marker), previous.backupKey)
            XCTAssertEqual(reopened.string(forKey: overrideKey), endpoint)
            try assertRecoveryBackup(in: reopened, recovery: previous, archive: first, overrides: [overrideKey: endpoint])
            if fault != .replacedBackup {
                try assertRecoveryBackup(in: reopened, recovery: next, archive: replacement, overrides: [overrideKey: endpoint])
            }

            try SharedDefaults.recoverCustomNetworks(next, in: reopened, validateAccess: {})
            XCTAssertTrue(try storedNetworks(in: reopened).isEmpty)
            XCTAssertNil(reopened.object(forKey: marker))
            XCTAssertNil(reopened.object(forKey: overrideKey))
            XCTAssertNil(reopened.object(forKey: previous.backupKey))
            XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.retainedBackup), next.backupKey)
            try assertRecoveryBackup(in: reopened, recovery: next, archive: replacement, overrides: [overrideKey: endpoint])
        }
    }

    func testInterruptedCleanupPreservesChangedOverridesAndReusesVerifiedBackup() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 42)
        let original = Data([0x7b])
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("http://old.example", forKey: overrideKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        var count = 0
        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, synchronizeDefaults: { storage in
            count += 1
            return count != 4 && storage.synchronize()
        }, validateAccess: {})
        XCTAssertEqual(count, 4)
        XCTAssertTrue(try storedNetworks(in: defaults).isEmpty)
        XCTAssertEqual(defaults.string(forKey: CustomNetworkRecovery.pendingBackup), recovery.backupKey)
        defaults.set("https://new.example", forKey: overrideKey)
        let reopened = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        for _ in 0..<2 { XCTAssertTrue(try loadedSnapshot(from: reopened).entriesByChainId.isEmpty) }
        XCTAssertEqual(reopened.string(forKey: overrideKey), "https://new.example")
        XCTAssertNil(reopened.object(forKey: CustomNetworkRecovery.pendingBackup))
        XCTAssertEqual(reopened.string(forKey: CustomNetworkRecovery.retainedBackup), recovery.backupKey)
        try assertRecoveryBackup(in: reopened, recovery: recovery, archive: original,
            overrides: [overrideKey: "http://old.example"])
    }

    func testCleanupAfterAnotherFailedSyncAndSuccessfulInsertionKeepsTheNewRoute() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 42)
        let previous = "https://previous.example"
        let original = Data([0x7b])
        defaults.set(previous, forKey: overrideKey)
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults,
            synchronizeDefaults: SynchronizationController(results: [true, true, true, false]).synchronize,
            validateAccess: {})
        XCTAssertEqual(SharedDefaults.insertNetwork(customNetwork(chainId: 42, rpcURLs: ["https://new.example"]),
            to: defaults, crossProcessLock: nil,
            synchronizeDefaults: SynchronizationController(results: [true, false, true]).synchronize), .inserted)
        XCTAssertEqual(defaults.string(forKey: CustomNetworkRecovery.pendingBackup), recovery.backupKey)
        defaults.set(previous, forKey: overrideKey)
        let reopened = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        let route = try loadedSnapshot(from: reopened).entriesByChainId[42]
        XCTAssertEqual(route?.rpcURL.absoluteString, previous)
        XCTAssertNil(reopened.object(forKey: CustomNetworkRecovery.pendingBackup))
        XCTAssertEqual(reopened.string(forKey: overrideKey), previous)
        try assertRecoveryBackup(in: reopened, recovery: recovery, archive: original, overrides: [overrideKey: previous])
    }

    func testCleanupReadbackFailureLeavesWorkForTheNextNetworkRead() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 42)
        defaults.set("https://old.example", forKey: overrideKey)
        defaults.set(Data([0x7b]), forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        var count = 0
        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, synchronizeDefaults: { storage in
            count += 1
            if count == 4 { storage.set("https://old.example", forKey: overrideKey) }
            return storage.synchronize()
        }, validateAccess: {})
        XCTAssertTrue(try storedNetworks(in: defaults).isEmpty)
        XCTAssertEqual(defaults.string(forKey: CustomNetworkRecovery.pendingBackup), recovery.backupKey)
        XCTAssertTrue(try loadedSnapshot(from: defaults).entriesByChainId.isEmpty)
        XCTAssertNil(defaults.object(forKey: overrideKey))
        XCTAssertNil(defaults.object(forKey: CustomNetworkRecovery.pendingBackup))
    }

    func testBackupReadbackFailurePreventsNetworkReset() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = Data([0x7b])
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        var count = 0
        XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults,
            synchronizeDefaults: { storage in
                count += 1
                if count == 2 { storage.set(Data([1]), forKey: recovery.backupKey) }
                return storage.synchronize()
            }, beforeReset: { XCTFail("Reset started without a verified backup") }, validateAccess: {}))
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
    }

    func testRecoveryCancelledDuringCredentialValidationDoesNotResetArchive() async throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = Data([0x7b])
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        let task = Task {
            var validations = 0
            do {
                try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {
                    validations += 1
                    if validations == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                })
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Unexpected error: \(error)")
                return false
            }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original)
    }

    func testPartiallyCorruptArchiveSalvagesValidRecordsAndRequiresExplicitRecovery() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let archive = try archiveWithMalformedNetwork(includingValidNetwork: true)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)

        guard case .corrupt(let initialSnapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
            return XCTFail("A partially corrupt archive must retain its repair status")
        }
        XCTAssertEqual(initialSnapshot.orderedEntries.map(\.chainId), [64_240])
        XCTAssertEqual(
            initialSnapshot.entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://rpc.example"
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        let added = customNetwork(chainId: 64_242, rpcURLs: ["https://second.example"])
        XCTAssertEqual(SharedDefaults.insertNetwork(added, to: defaults), .repairRequired)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        XCTAssertEqual(
            Set(defaults.persistentDomain(forName: suiteName)?.keys.map { $0 } ?? []),
            [SharedDefaults.customEthereumNetworksKey]
        )
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        XCTAssertNil(defaults.object(forKey: recovery.backupKey))
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)

        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: archive)
        XCTAssertTrue(try storedNetworks(in: defaults).isEmpty)
        XCTAssertEqual(SharedDefaults.insertNetwork(added, to: defaults), .inserted)
        XCTAssertEqual(try storedNetworks(in: defaults).map(\.chainId), ["0xfaf2"])
        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: archive)
    }

    func testInsertionChecksExistingNetworksBeforeRequiringRepair() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let saved = customNetwork(chainId: 64_240, rpcURLs: ["https://archived.example"])
        let archive = try JSONSerialization.data(withJSONObject: [
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)),
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ], options: [.prettyPrinted, .sortedKeys])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let orphanKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_242)
        let overrides: [String: Any] = [
            overrideKey: "https://legacy.example", orphanKey: "https://orphan.example",
            "customEthereumNetworkNode_unparseable": Data([1, 2, 3]),
        ]
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        for (key, value) in overrides { defaults.set(value, forKey: key) }
        let requests: [(EthereumNetworkFromDapp, CustomNetworkInsertionResult)] = [
            (customNetwork(chainId: 64_240, rpcURLs: ["https://legacy.example"]), .matching),
            (saved, .conflict),
            (customNetwork(chainId: 64_242, rpcURLs: ["https://new.example"]), .repairRequired),
        ]

        for (network, expected) in requests {
            XCTAssertEqual(SharedDefaults.insertNetwork(network, to: defaults), expected)
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
            let currentOverrides = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("customEthereumNetworkNode_") }
            XCTAssertTrue(NSDictionary(dictionary: currentOverrides).isEqual(to: overrides))
            guard case .corrupt(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
                return XCTFail("Read-only insertion checks must preserve the archive's repair status")
            }
            XCTAssertEqual(snapshot.orderedEntries.map(\.chainId), [64_240])
            XCTAssertEqual(snapshot.entriesByChainId[64_240]?.rpcURL.absoluteString, "https://legacy.example")
        }
    }

    func testRecoveryBackupPreservesAllLegacyOverridesAfterSameChainReaddition() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let rescued = customNetwork(chainId: 64_240, rpcURLs: [])
        let record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rescued))
        let original = try JSONSerialization.data(withJSONObject: [record, ["chainId": "0xfaf1", "chainName": "Incomplete"]])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let orphanKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_242)
        let invalidChainKey = "customEthereumNetworkNode_unparseable"
        let originalOverrides: [String: Any] = [
            overrideKey: "https://old.example", orphanKey: "https://orphan.example",
            invalidChainKey: Data([1, 2, 3]),
        ]
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        for (key, value) in originalOverrides { defaults.set(value, forKey: key) }
        defaults.set("unchanged", forKey: "otherPreference")
        guard case .corrupt(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
            return XCTFail("Expected a partially corrupt archive")
        }
        XCTAssertEqual(snapshot.entriesByChainId[64_240]?.rpcURL.absoluteString, "https://old.example")
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))

        try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original, overrides: originalOverrides)
        XCTAssertNil(defaults.object(forKey: overrideKey))
        XCTAssertEqual(SharedDefaults.insertNetwork(
            customNetwork(chainId: 64_240, rpcURLs: ["https://new.example"]), to: defaults), .inserted)

        XCTAssertEqual(try loadedSnapshot(from: defaults).entriesByChainId[64_240]?.rpcURL.absoluteString, "https://new.example")
        XCTAssertNil(defaults.object(forKey: overrideKey))
        XCTAssertNil(defaults.object(forKey: orphanKey))
        XCTAssertEqual(defaults.data(forKey: invalidChainKey), Data([1, 2, 3]))
        XCTAssertEqual(defaults.string(forKey: "otherPreference"), "unchanged")
        try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original, overrides: originalOverrides)
    }

    func testAllInvalidNetworkArraysRequireExplicitRecovery() throws {
        let originals = [try archiveWithMalformedNetwork(includingValidNetwork: false), Data("[null, 1, \"invalid\"]".utf8)]
        for original in originals {
            let (defaults, suiteName) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
            guard case .corrupt = SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
                return XCTFail("An array with no decodable records must report corruption")
            }
            XCTAssertEqual(SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_240, rpcURLs: ["https://new.example"]), to: defaults), .repairRequired)
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))

            try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, validateAccess: {})

            try assertRecoveryBackup(in: defaults, recovery: recovery, archive: original)
            XCTAssertTrue(try loadedSnapshot(from: defaults).orderedEntries.isEmpty)
            XCTAssertNil(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        }
    }

    func testMixedValidAndInvalidArchiveRetainsValidCustomNetworks() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let valid = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://valid.example"]
        )
        defaults.set(
            try JSONEncoder().encode([valid]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )
        let cache = CustomNetworkCache(loader: {
            SharedDefaults.loadCustomNetworkSnapshotResult(from: UserDefaultsPreferenceStorage(suiteName: suiteName)!)
        })
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])

        let invalid = customNetwork(
            chainId: 0,
            rpcURLs: ["https://invalid.example"]
        )
        defaults.set(
            try JSONEncoder().encode([valid, invalid]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )
        cache.invalidate()

        XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
        guard case .corrupt(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(
            from: defaults
        ) else {
            return XCTFail("Expected valid records to be salvaged")
        }
        XCTAssertEqual(snapshot.orderedEntries.map(\.chainId), [64_240])
    }

    func testFreshSnapshotReportsReadFailureWhileUIRetainsLastGoodSnapshot() throws {
        let snapshot = CustomNetworkSnapshot(records: [
            customNetwork(chainId: 64_240, rpcURLs: ["https://reviewed.example"]),
        ])
        let result = Mutex(CustomNetworkSnapshotLoadResult.loaded(snapshot))
        let cache = CustomNetworkCache(loader: { result.withLock { $0 } })
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])

        result.withLock { $0 = .unavailable }
        guard case .unavailable = cache.refreshSnapshot() else {
            return XCTFail("A fresh approval read must expose temporary storage failure")
        }
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])

        result.withLock { $0 = .corrupt(recovered: snapshot) }
        guard case .corrupt(let salvaged) = cache.refreshSnapshot() else { return XCTFail("Expected partial corruption") }
        XCTAssertNotNil(salvaged.entriesByChainId[64_240])
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])

        result.withLock { $0 = .corrupt(recovered: .empty) }
        guard case .corrupt = cache.refreshSnapshot() else { return XCTFail("Expected corrupt storage status") }
        XCTAssertTrue(cache.snapshot().orderedEntries.isEmpty)

        result.withLock { $0 = .loaded(snapshot) }
        guard case .loaded(let recovered) = cache.refreshSnapshot() else { return XCTFail("Expected a fresh recovered snapshot") }
        XCTAssertNotNil(recovered.entriesByChainId[64_240])
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])
    }

    func testSlowRefreshKeepsDisplayResponsiveWhileRoutingWaitsForFreshSnapshot() {
        let initial = cacheSnapshot(chainId: 64_240)
        let updated = cacheSnapshot(chainId: 64_241)
        for nextResult in [CustomNetworkSnapshotLoadResult.loaded(updated), .corrupt(recovered: .empty), .unavailable] {
            let reads = Mutex(0)
            let entered = expectation(description: "Refresh loader entered")
            let refreshed = expectation(description: "Refresh completed")
            let displayed = expectation(description: "Cached display read completed")
            let routingEntered = expectation(description: "Routing read started")
            let routed = expectation(description: "Routing read completed")
            let release = DispatchGroup()
            release.enter()
            let released = Mutex(false)
            let open: @Sendable () -> Void = {
                let shouldRelease = released.withLock { value in
                    guard !value else { return false }
                    value = true
                    return true
                }
                if shouldRelease { release.leave() }
            }
            defer { open() }
            let cache = CustomNetworkCache(loader: {
                let read = reads.withLock { $0 += 1; return $0 }
                if read == 1 { return .loaded(initial) }
                if read == 2 {
                    entered.fulfill()
                    release.wait()
                }
                return nextResult
            })
            XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
            let refreshResult = Mutex<CustomNetworkSnapshotLoadResult?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = cache.refreshSnapshot()
                refreshResult.withLock { $0 = result }
                refreshed.fulfill()
            }
            wait(for: [entered], timeout: 2)
            let routingResult = Mutex<CustomNetworkSnapshot?>(nil)
            let routedBeforeRelease = Mutex(false)
            DispatchQueue.global(qos: .userInitiated).async {
                routingEntered.fulfill()
                let result = cache.routingSnapshot()
                routedBeforeRelease.withLock { $0 = !released.withLock { $0 } }
                routingResult.withLock { $0 = result }
                routed.fulfill()
            }
            let displayResult = Mutex<CustomNetworkSnapshot?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = cache.snapshot()
                displayResult.withLock { $0 = result }
                displayed.fulfill()
            }
            wait(for: [routingEntered, displayed], timeout: 2)
            XCTAssertEqual(displayResult.withLock { $0?.orderedEntries.map(\.chainId) }, [64_240])
            XCTAssertEqual(reads.withLock { $0 }, 2)
            open()
            wait(for: [refreshed, routed], timeout: 2)
            XCTAssertFalse(routedBeforeRelease.withLock { $0 })
            switch (nextResult, refreshResult.withLock { $0 }) {
            case (.loaded, .loaded(let result)?):
                XCTAssertEqual(result.orderedEntries.map(\.chainId), [64_241])
                XCTAssertEqual(routingResult.withLock { $0?.orderedEntries.map(\.chainId) }, [64_241])
                XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_241])
                XCTAssertEqual(reads.withLock { $0 }, 2)
            case (.corrupt, .corrupt(let result)?):
                XCTAssertTrue(result.orderedEntries.isEmpty)
                XCTAssertEqual(routingResult.withLock { $0?.orderedEntries.map(\.chainId) }, [])
                XCTAssertTrue(cache.snapshot().orderedEntries.isEmpty)
                XCTAssertEqual(reads.withLock { $0 }, 2)
            case (.unavailable, .unavailable?):
                XCTAssertNil(routingResult.withLock { $0 })
                XCTAssertEqual(reads.withLock { $0 }, 3)
                XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
            default:
                XCTFail("Routing must observe the completed refresh outcome")
            }
        }
    }

    func testContendedFreshSnapshotIsRetryableWithoutStartingAnotherLoad() {
        for refresh in [false, true] {
            let initial = cacheSnapshot(chainId: 64_240)
            let updated = cacheSnapshot(chainId: 64_241)
            let reads = Mutex(0)
            let entered = expectation(description: "Cold load entered")
            let loaded = expectation(description: "Cold load completed")
            let contended = expectation(description: "Contended refresh returned before the load completed")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let cache = CustomNetworkCache(loader: {
                if reads.withLock({ $0 += 1; return $0 }) == 1 {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 10)
                    return .loaded(initial)
                }
                return .loaded(updated)
            })
            let first = Mutex<CustomNetworkSnapshotLoadResult?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = refresh ? cache.refreshSnapshot() : .loaded(cache.snapshot())
                first.withLock { $0 = result }
                loaded.fulfill()
            }
            wait(for: [entered], timeout: 2)
            let second = Mutex<CustomNetworkSnapshotLoadResult?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = cache.refreshSnapshot()
                second.withLock { $0 = result }
                contended.fulfill()
            }
            wait(for: [contended], timeout: 2)
            guard case .unavailable? = second.withLock({ $0 }) else {
                return XCTFail("A contended refresh must return a retryable result")
            }
            XCTAssertEqual(reads.withLock { $0 }, 1)
            release.signal()
            wait(for: [loaded], timeout: 2)
            guard case .loaded(let available)? = first.withLock({ $0 }) else {
                return XCTFail("Contention must not discard the active load")
            }
            XCTAssertEqual(available.orderedEntries.map(\.chainId), [64_240])
            XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
            XCTAssertEqual(reads.withLock { $0 }, 1)
            guard case .loaded(let latest) = cache.refreshSnapshot() else {
                return XCTFail("A refresh must succeed after the active load finishes")
            }
            XCTAssertEqual(latest.orderedEntries.map(\.chainId), [64_241])
            XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_241])
            XCTAssertEqual(reads.withLock { $0 }, 2)
        }
    }

    func testConcurrentInvalidatedSnapshotsShareOneDisplayReload() {
        let initial = cacheSnapshot(chainId: 64_240)
        let updated = cacheSnapshot(chainId: 64_241)
        let reads = Mutex(0)
        let readerCount = 16
        let entered = expectation(description: "Display reload entered")
        let started = expectation(description: "Concurrent display readers started")
        started.expectedFulfillmentCount = readerCount
        let finished = expectation(description: "Concurrent display readers completed")
        finished.expectedFulfillmentCount = readerCount
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let cache = CustomNetworkCache(loader: {
            let read = reads.withLock { $0 += 1; return $0 }
            if read == 1 { return .loaded(initial) }
            if read == 2 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }
            return .loaded(updated)
        })
        XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
        cache.invalidate()
        let observed = Mutex([[Int]]())
        for _ in 0..<readerCount {
            DispatchQueue.global(qos: .userInitiated).async {
                started.fulfill()
                let result = cache.snapshot()
                observed.withLock { $0.append(result.orderedEntries.map(\.chainId)) }
                finished.fulfill()
            }
        }
        wait(for: [started, entered], timeout: 2)
        XCTAssertEqual(reads.withLock { $0 }, 2)
        release.signal()
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(observed.withLock { $0 }, Array(repeating: [64_241], count: readerCount))
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }

    func testInvalidationDuringLoadPreventsPublishingItsSnapshot() {
        for refresh in [false, true] {
            let initial = cacheSnapshot(chainId: 64_240)
            let stale = cacheSnapshot(chainId: 64_241)
            let current = cacheSnapshot(chainId: 64_242)
            let reads = Mutex(0)
            let entered = expectation(description: "Load entered")
            let invalidated = expectation(description: "Cache invalidated during load")
            let finished = expectation(description: "Invalidated load finished")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let cache = CustomNetworkCache(loader: {
                switch reads.withLock({ $0 += 1; return $0 }) {
                case 1:
                    return .loaded(initial)
                case 2:
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 10)
                    return .loaded(stale)
                default:
                    return .loaded(current)
                }
            })
            XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
            if !refresh { cache.invalidate() }
            let outcome = Mutex<CustomNetworkSnapshotLoadResult?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = refresh ? cache.refreshSnapshot() : .loaded(cache.snapshot())
                outcome.withLock { $0 = result }
                finished.fulfill()
            }
            wait(for: [entered], timeout: 2)
            DispatchQueue.global(qos: .userInitiated).async {
                cache.invalidate()
                invalidated.fulfill()
            }
            wait(for: [invalidated], timeout: 2)
            release.signal()
            wait(for: [finished], timeout: 2)
            if refresh {
                guard case .unavailable? = outcome.withLock({ $0 }) else {
                    return XCTFail("An invalidated fresh load must not authorize a request")
                }
                XCTAssertEqual(reads.withLock { $0 }, 2)
            } else {
                guard case .loaded(let result)? = outcome.withLock({ $0 }) else {
                    return XCTFail("Expected the current snapshot after retrying the invalidated load")
                }
                XCTAssertEqual(result.orderedEntries.map(\.chainId), [64_242])
                XCTAssertEqual(reads.withLock { $0 }, 3)
            }
            XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_242])
            XCTAssertEqual(reads.withLock { $0 }, 3)
        }
    }

    func testSnapshotFailsClosedWhenItsRetryIsAlsoInvalidated() {
        let initial = cacheSnapshot(chainId: 64_240)
        let superseded = cacheSnapshot(chainId: 64_241)
        let current = cacheSnapshot(chainId: 64_242)
        let reads = Mutex(0)
        let entered = [
            expectation(description: "Reload entered"),
            expectation(description: "Retry entered"),
        ]
        let finished = expectation(description: "Snapshot stopped retrying")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let cache = CustomNetworkCache(loader: {
            let read = reads.withLock { $0 += 1; return $0 }
            if read == 1 { return .loaded(initial) }
            if read <= 3 {
                entered[read - 2].fulfill()
                _ = release.wait(timeout: .now() + 10)
                return .loaded(superseded)
            }
            return .loaded(current)
        })
        XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
        cache.invalidate()
        let outcome = Mutex<CustomNetworkSnapshot?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = cache.snapshot()
            outcome.withLock { $0 = result }
            finished.fulfill()
        }
        for loadEntered in entered {
            wait(for: [loadEntered], timeout: 2)
            cache.invalidate()
            release.signal()
        }
        wait(for: [finished], timeout: 2)

        XCTAssertEqual(outcome.withLock { $0?.orderedEntries.isEmpty }, true)
        XCTAssertEqual(reads.withLock { $0 }, 3)
        XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_242])
        XCTAssertEqual(reads.withLock { $0 }, 4)
    }

    private func cacheSnapshot(chainId: Int) -> CustomNetworkSnapshot {
        CustomNetworkSnapshot(records: [customNetwork(chainId: chainId, rpcURLs: ["https://rpc.example"])])
    }

    func testLastValidDuplicateWins() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = customNetwork(
            chainId: 64_240,
            name: "First",
            rpcURLs: ["https://first.example"]
        )
        defaults.set(
            try JSONEncoder().encode([first]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )
        let cache = CustomNetworkCache(loader: {
            SharedDefaults.loadCustomNetworkSnapshotResult(from: UserDefaultsPreferenceStorage(suiteName: suiteName)!)
        })
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])

        let duplicate = customNetwork(
            chainId: 64_240,
            name: "Second",
            rpcURLs: ["https://second.example"]
        )
        let invalidDuplicate = customNetwork(
            chainId: 64_240,
            name: "Invalid",
            rpcURLs: ["ws://invalid.example"]
        )
        defaults.set(
            try JSONEncoder().encode([first, duplicate, invalidDuplicate]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )
        cache.invalidate()

        XCTAssertEqual(
            cache.snapshot().entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://second.example"
        )
        guard case .corrupt(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(
            from: defaults
        ) else {
            return XCTFail("Expected the duplicate archive to remain readable")
        }
        XCTAssertEqual(snapshot.orderedEntries.map(\.chainId), [64_240])
        XCTAssertEqual(snapshot.orderedEntries.first?.definition.chainName, "Second")
    }

    func testExactLegacyDuplicateRemainsReadable() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = customNetwork(
            chainId: 64_240,
            name: "Repeated",
            rpcURLs: ["https://rpc.example"]
        )
        defaults.set(
            try JSONEncoder().encode([network, network]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )

        guard case .loaded(let snapshot) =
                SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) else {
            return XCTFail("Expected an exact legacy duplicate to remain readable")
        }
        XCTAssertEqual(snapshot.orderedEntries.map(\.chainId), [64_240])
    }

    func testInsertionOmitsExplorerURLsOnlyOnNewNetworks() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var stored = customNetwork(chainId: 64_240, rpcURLs: ["https://first.example"])
        stored.blockExplorerUrls = ["https://first.example/explorer"]
        defaults.set(try JSONEncoder().encode([stored]), forKey: SharedDefaults.customEthereumNetworksKey)
        var added = customNetwork(chainId: 64_241, rpcURLs: ["https://second.example"])
        added.blockExplorerUrls = ["https://second.example/explorer"]

        XCTAssertEqual(SharedDefaults.insertNetwork(stored, to: defaults), .matching)
        XCTAssertEqual(SharedDefaults.insertNetwork(added, to: defaults), .inserted)
        let records = try storedNetworks(in: defaults)
        XCTAssertEqual(records.map(\.blockExplorerUrls), [stored.blockExplorerUrls, []])
        XCTAssertEqual(records.map(\.rpcUrls), [stored.rpcUrls, added.rpcUrls])
        XCTAssertEqual(added.blockExplorerUrls, ["https://second.example/explorer"])
    }

    func testInsertionUsesOneArchiveAndSnapshotUsesArchivedRPC() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = customNetwork(
            chainId: 64_240,
            name: "First",
            rpcURLs: ["https://first.example"]
        )
        let second = customNetwork(
            chainId: 64_241,
            name: "Second",
            rpcURLs: ["http://1.1.1.1:8545"]
        )

        XCTAssertEqual(SharedDefaults.insertNetwork(first, to: defaults), .inserted)
        XCTAssertEqual(SharedDefaults.insertNetwork(second, to: defaults), .inserted)

        let records = try storedNetworks(in: defaults)
        XCTAssertEqual(records.map(\.chainName), ["First", "Second"])
        let snapshot = try loadedSnapshot(from: defaults)
        XCTAssertEqual(snapshot.orderedEntries.map(\.rpcURL.absoluteString), [
            "https://first.example",
            "http://1.1.1.1:8545",
        ])
        XCTAssertEqual(
            Set(defaults.persistentDomain(forName: suiteName)?.keys.map { $0 } ?? []),
            [SharedDefaults.customEthereumNetworksKey]
        )
    }

    func testInsertionStoresValidHTTPAndHTTPSURLsAndReloadsPreferredEndpoint() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = customNetwork(
            chainId: 64_240,
            rpcURLs: [
                "https://10.0.0.1:8545",
                "https://safe.example",
                "http://rpc.example:8545",
                "http://1.1.1.1:8545",
                "ws://localhost:8546",
                "file:///tmp/node",
                "relative-endpoint",
            ]
        )

        XCTAssertEqual(SharedDefaults.insertNetwork(network, to: defaults), .inserted)

        let stored = try XCTUnwrap(storedNetworks(in: defaults).first)
        XCTAssertEqual(stored.rpcUrls, [
            "https://10.0.0.1:8545",
            "https://safe.example",
            "http://rpc.example:8545",
            "http://1.1.1.1:8545",
        ])
        XCTAssertEqual(
            SharedDefaults.insertNetwork(network, to: defaults),
            .matching
        )
        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://10.0.0.1:8545"
        )
    }

    func testStoredLocalPrivateAndInsecureRPCEndpointsRemainReadable() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let networks = [
            customNetwork(chainId: 64_240, rpcURLs: ["http://localhost:8545"]),
            customNetwork(chainId: 64_241, rpcURLs: ["https://10.0.0.1:8545"]),
            customNetwork(chainId: 64_242, rpcURLs: ["http://rpc.example:8545"]),
            customNetwork(
                chainId: 64_243,
                rpcURLs: ["http://localhost:9545", "https://10.0.0.2:9545"]
            ),
        ]
        let archive = try JSONEncoder().encode(networks)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)

        let snapshot = try loadedSnapshot(from: defaults)

        XCTAssertEqual(snapshot.orderedEntries.map(\.rpcURL.absoluteString), [
            "http://localhost:8545",
            "https://10.0.0.1:8545",
            "http://rpc.example:8545",
            "https://10.0.0.2:9545",
        ])
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
    }

    func testMixedArchivePrefersFirstHTTPSUnlessOverridden() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = customNetwork(
            chainId: 64_240,
            rpcURLs: [
                "https://localhost:8545",
                "https://safe.example",
            ]
        )
        let archive = try JSONEncoder().encode([network])
        let key = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)

        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://localhost:8545"
        )

        defaults.set("http://localhost:9545", forKey: key)

        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_240]?.rpcURL.absoluteString,
            "http://localhost:9545"
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
    }

    func testLegacyNodeOverrideWinsAndInvalidOverrideFallsBack() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://archived.example"]
        )
        let archive = try JSONEncoder().encode([network])
        let key = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("http://localhost:9545", forKey: key)

        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_240]?.rpcURL.absoluteString,
            "http://localhost:9545"
        )

        defaults.set("ws://localhost:9546", forKey: key)

        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://archived.example"
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
    }

    func testLegacyOverrideRescuesDamagedLastDuplicateAndSurvivesRewrite() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = customNetwork(
            chainId: 64_240,
            name: "First",
            rpcURLs: ["https://first.example"]
        )
        let damaged = customNetwork(
            chainId: 64_240,
            name: "Rescued",
            rpcURLs: ["ws://damaged.example"]
        )
        let archive = try JSONEncoder().encode([first, damaged])
        let key = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("http://localhost:9545", forKey: key)

        let initial = try loadedSnapshot(from: defaults)
        XCTAssertEqual(initial.entriesByChainId[64_240]?.definition.chainName, "Rescued")
        XCTAssertEqual(
            initial.entriesByChainId[64_240]?.rpcURL.absoluteString,
            "http://localhost:9545"
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)

        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_241, rpcURLs: ["https://new.example"]),
                to: defaults
            ),
            .inserted
        )
        XCTAssertEqual(try storedNetworks(in: defaults).map(\.chainName), [
            "First",
            "Rescued",
            "Custom",
        ])
        let rewritten = try loadedSnapshot(from: defaults)
        XCTAssertEqual(rewritten.entriesByChainId[64_240]?.definition.chainName, "Rescued")
        XCTAssertEqual(
            rewritten.entriesByChainId[64_240]?.rpcURL.absoluteString,
            "http://localhost:9545"
        )
    }

    func testNewInsertionRemovesOrphanLegacyOverride() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let existing = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://existing.example"]
        )
        let key = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_241)
        defaults.set(
            try JSONEncoder().encode([existing]),
            forKey: SharedDefaults.customEthereumNetworksKey
        )
        defaults.set("http://localhost:8545", forKey: key)

        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_241, rpcURLs: ["https://new.example"]),
                to: defaults
            ),
            .inserted
        )

        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertEqual(
            try loadedSnapshot(from: defaults)
                .entriesByChainId[64_241]?.rpcURL.absoluteString,
            "https://new.example"
        )
    }

    func testInsertionMatchesLegacyOverrideInsteadOfArchivedEndpoint() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let archived = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://archived.example"]
        )
        let matchingOverride = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://override.example"]
        )
        let archive = try JSONEncoder().encode([archived])
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set(
            "https://override.example",
            forKey: SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        )

        XCTAssertEqual(
            SharedDefaults.insertNetwork(matchingOverride, to: defaults),
            .matching
        )
        XCTAssertEqual(
            SharedDefaults.insertNetwork(archived, to: defaults),
            .conflict
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
    }

    func testStoredLocalArchiveMatchesExactlyAndStillRejectsConflicts() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let existing = customNetwork(
            chainId: 64_240,
            name: "Local Development",
            rpcURLs: ["http://localhost:8545"]
        )
        let archive = try JSONEncoder().encode([existing])
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)

        XCTAssertEqual(
            SharedDefaults.insertNetwork(existing, to: defaults),
            .matching
        )
        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(
                    chainId: 64_240,
                    name: "Local Development",
                    rpcURLs: ["http://localhost:9545"]
                ),
                to: defaults
            ),
            .conflict
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
    }

    func testStoredLocalOverrideMatchesExactlyAndStillRejectsConflicts() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let archived = customNetwork(
            chainId: 64_240,
            name: "Overridden Development",
            rpcURLs: ["https://archived.example"]
        )
        let archive = try JSONEncoder().encode([archived])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("http://10.0.0.4:8545", forKey: overrideKey)

        let matching = customNetwork(
            chainId: 64_240,
            name: "Overridden Development",
            rpcURLs: [
                "http://10.0.0.4:8545",
                "https://archived.example",
            ]
        )
        XCTAssertEqual(SharedDefaults.insertNetwork(matching, to: defaults), .matching)

        let missingEffectiveEndpoint = customNetwork(
            chainId: 64_240,
            name: "Overridden Development",
            rpcURLs: ["https://archived.example"]
        )
        XCTAssertEqual(
            SharedDefaults.insertNetwork(missingEffectiveEndpoint, to: defaults),
            .conflict
        )

        var conflict = matching
        conflict.nativeCurrency.symbol = "DIFFERENT"
        XCTAssertEqual(SharedDefaults.insertNetwork(conflict, to: defaults), .conflict)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "http://10.0.0.4:8545")
    }

    func testNormalizedRPCMatchIgnoresChainNameAndRejectsDecimalChanges() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = customNetwork(
            chainId: 64_240,
            name: "First",
            rpcURLs: ["https://RPC.EXAMPLE:443"]
        )
        let matching = customNetwork(
            chainId: 64_240,
            name: "First",
            rpcURLs: ["https://rpc.example/"]
        )
        let renamed = customNetwork(
            chainId: 64_240,
            name: "Different",
            rpcURLs: ["https://rpc.example/"]
        )
        var currencyConflict = matching
        currencyConflict.nativeCurrency.decimals = 6

        XCTAssertEqual(SharedDefaults.insertNetwork(first, to: defaults), .inserted)
        let archive = defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)
        XCTAssertEqual(SharedDefaults.insertNetwork(matching, to: defaults), .matching)
        XCTAssertEqual(SharedDefaults.insertNetwork(renamed, to: defaults), .matching)
        XCTAssertEqual(
            SharedDefaults.insertNetwork(currencyConflict, to: defaults),
            .conflict
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        XCTAssertEqual(try storedNetworks(in: defaults).count, 1)
    }

    func testDisplayNamesMatchWithoutChangingStoredDefinitionOrLegacyOverride() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let existing = customNetwork(
            chainId: 64_240,
            name: "Saved Network",
            rpcURLs: ["https://archived.example"]
        )
        let archive = try JSONEncoder().encode([existing])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        let legacyOverride = "https://RPC.EXAMPLE:443"
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set(legacyOverride, forKey: overrideKey)

        var renamedChain = existing
        renamedChain.chainName = "Localized Network"
        renamedChain.rpcUrls = ["https://rpc.example/"]
        var renamedCurrency = existing
        renamedCurrency.nativeCurrency.name = "Localized Coin"
        renamedCurrency.rpcUrls = ["https://rpc.example/"]

        for requested in [renamedChain, renamedCurrency] {
            XCTAssertEqual(SharedDefaults.insertNetwork(requested, to: defaults), .matching)
            XCTAssertEqual(
                defaults.data(forKey: SharedDefaults.customEthereumNetworksKey),
                archive
            )
            XCTAssertEqual(defaults.string(forKey: overrideKey), legacyOverride)
        }
    }

    func testLocalAndPublicHTTPSEndpointsRoundTrip() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let urls = [
            "http://localhost:8545", "http://127.0.0.1:8545",
            "http://192.168.1.1", "https://10.0.0.1:8545",
            "https://node.local", "http://node:8545",
            "http://[::1]:8545", "https://[fd00::1]",
            "https://[2606:4700:4700::1111]", "http://rpc.example:8545",
            "https://rpc.example", "HTTP://rpc.example:8545",
        ]
        for (index, url) in urls.enumerated() {
            let chainId = 64_240 + index
            XCTAssertEqual(SharedDefaults.insertNetwork(
                customNetwork(chainId: chainId, rpcURLs: [url]),
                to: defaults
            ), .inserted, url)
            XCTAssertEqual(
                try loadedSnapshot(from: defaults)
                    .entriesByChainId[chainId]?.rpcURL,
                URL(string: url), url
            )
        }
        XCTAssertEqual(try storedNetworks(in: defaults).count, urls.count)
    }

    func testInvalidAndUnsupportedRPCEndpointsAreRejectedWithoutWrites() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        for value in [
            "relative-endpoint", "http://", "https:///path",
            "ws://localhost:8546", "wss://rpc.example", "file:///tmp/node",
        ] {
            XCTAssertEqual(SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_240, rpcURLs: [value]),
                to: defaults
            ), .unavailable, value)
        }
        XCTAssertNil(defaults.object(forKey: SharedDefaults.customEthereumNetworksKey))
    }

    func testRPCSelectionPrefersHTTPSThenFirstHTTP() {
        let secure = customNetwork(
            chainId: 64_240,
            rpcURLs: [
                "http://localhost:8545",
                "http://1.1.1.1:8545",
                "https://secure.example",
            ]
        )
        let literalHTTP = customNetwork(
            chainId: 64_241,
            rpcURLs: ["http://192.168.1.1", "http://1.1.1.1:9545"]
        )

        XCTAssertEqual(secure.defaultRpcUrl, "https://secure.example")
        XCTAssertEqual(literalHTTP.defaultRpcUrl, "http://192.168.1.1")
    }

    func testFailedSynchronizationRestoresPreviousArchive() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let existing = customNetwork(
            chainId: 64_240,
            rpcURLs: ["https://existing.example"]
        )
        let existingArchive = try JSONEncoder().encode([existing])
        defaults.set(existingArchive, forKey: SharedDefaults.customEthereumNetworksKey)
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_241)
        defaults.set("http://localhost:8545", forKey: overrideKey)
        let synchronization = SynchronizationController(results: [true, false, true])

        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_241, rpcURLs: ["https://new.example"]),
                to: defaults,
                crossProcessLock: nil,
                synchronizeDefaults: synchronization.synchronize
            ),
            .unavailable
        )
        XCTAssertEqual(
            defaults.data(forKey: SharedDefaults.customEthereumNetworksKey),
            existingArchive
        )
        XCTAssertEqual(defaults.string(forKey: overrideKey), "http://localhost:8545")
    }

    private func makeDefaults() -> (UserDefaultsPreferenceStorage, String) {
        let suiteName = "org.lil.wallet.tests.custom-networks.\(UUID().uuidString)"
        let defaults = UserDefaultsPreferenceStorage(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func assertRecoveryBackup(
        in defaults: UserDefaultsPreferenceStorage,
        recovery: CustomNetworkRecovery,
        archive: Any,
        overrides: [String: Any] = [:],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try XCTUnwrap(defaults.data(forKey: recovery.backupKey), file: file, line: line)
        let snapshot = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], file: file, line: line)
        XCTAssertTrue(NSDictionary(dictionary: snapshot).isEqual(to: ["archive": archive, "nodeOverrides": overrides]), file: file, line: line)
    }

    private func archiveWithMalformedNetwork(includingValidNetwork: Bool) throws -> Data {
        var records: [Any] = [["chainId": "0xfaf1", "chainName": "Incomplete"]]
        if includingValidNetwork {
            records.insert(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
                customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"])
            )), at: 0)
        }
        return try JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
    }

    private func loadedSnapshot(
        from defaults: UserDefaultsPreferenceStorage,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> CustomNetworkSnapshot {
        let snapshot: CustomNetworkSnapshot?
        if case .loaded(let loaded) = SharedDefaults.loadCustomNetworkSnapshotResult(
            from: defaults
        ) {
            snapshot = loaded
        } else {
            snapshot = nil
        }
        return try XCTUnwrap(
            snapshot,
            "Expected a loaded custom-network snapshot",
            file: file,
            line: line
        )
    }



    private func storedNetworks(
        in defaults: UserDefaultsPreferenceStorage
    ) throws -> [EthereumNetworkFromDapp] {
        let data = try XCTUnwrap(
            defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)
        )
        return try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: data)
    }

    private func customNetwork(
        chainId: Int,
        name: String = "Custom",
        rpcURLs: [String]
    ) -> EthereumNetworkFromDapp {
        return EthereumNetworkFromDapp(
            chainId: String.hex(chainId, withPrefix: true),
            rpcUrls: rpcURLs,
            blockExplorerUrls: [],
            nativeCurrency: .init(
                decimals: 18,
                name: "Custom Coin",
                symbol: "CUSTOM"
            ),
            chainName: name
        )
    }

}

private final class SynchronizationController {
    private var results: [Bool]

    init(results: [Bool]) {
        self.results = results
    }

    func synchronize(_ defaults: any SharedPreferenceStorage) -> Bool {
        guard !results.isEmpty else { return false }
        return results.removeFirst() ? defaults.synchronize() : false
    }
}

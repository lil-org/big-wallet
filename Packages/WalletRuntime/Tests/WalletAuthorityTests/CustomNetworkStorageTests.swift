import WalletDomain
// ∅ 2026 lil org

import Foundation
import Synchronization
import XCTest
@testable import WalletAuthority
import WalletRuntimeTestSupport

final class CustomNetworkStorageTests: XCTestCase {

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
            XCTAssertEqual(try loadedSnapshot(from: defaults).orderedEntries.map(\.chainId), [64_240])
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
            .unavailable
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

            XCTAssertTrue(NSDictionary(dictionary: ["value": try XCTUnwrap(defaults.object(forKey: recovery.backupKey))])
                .isEqual(to: ["value": original]))
            XCTAssertTrue(try storedNetworks(in: defaults).isEmpty)
            XCTAssertEqual(defaults.string(forKey: overrideKey), "https://old.example")
            XCTAssertEqual(defaults.string(forKey: "otherPreference"), "unchanged")
            let network = customNetwork(chainId: 64_240, rpcURLs: ["https://new.example"])
            XCTAssertEqual(SharedDefaults.insertNetwork(network, to: defaults), .inserted)
            XCTAssertEqual(try loadedSnapshot(from: defaults).entriesByChainId[64_240]?.rpcURL.absoluteString,
                "https://new.example")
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

    func testRecoveryRequiresAccessBeforePreparingAndBeforeReplacingArchive() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = Data([0x7b])
        defaults.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        XCTAssertThrowsError(try SharedDefaults.prepareCustomNetworkRecovery(from: defaults) {
            throw WalletCredentialError.authorizationUnavailable
        })
        for deniedValidation in [1, 2] {
            let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
            var validations = 0
            XCTAssertThrowsError(try SharedDefaults.recoverCustomNetworks(recovery, in: defaults) {
                validations += 1
                if validations == deniedValidation { throw WalletCredentialError.authorizationUnavailable }
            }) {
                guard case WalletCredentialError.authorizationUnavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertEqual(validations, deniedValidation)
            XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
            XCTAssertEqual(defaults.data(forKey: recovery.backupKey), deniedValidation == 2 ? original : nil)
        }
    }

    func testRecoveryPreservesArchiveAcrossSynchronizationFailures() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = Data([0x7b])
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
                XCTAssertEqual(defaults.data(forKey: recovery.backupKey), original)
            }
        }
    }

    func testRepeatedRecoveryKeepsEveryOriginalBackup() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = Data([0x7b])
        defaults.set(first, forKey: SharedDefaults.customEthereumNetworksKey)
        let initial = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        try SharedDefaults.recoverCustomNetworks(initial, in: defaults, validateAccess: {})
        let second = Data([0x5b])
        defaults.set(second, forKey: SharedDefaults.customEthereumNetworksKey)
        let next = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        try SharedDefaults.recoverCustomNetworks(next, in: defaults, validateAccess: {})
        XCTAssertNotEqual(initial.backupKey, next.backupKey)
        XCTAssertEqual(defaults.data(forKey: initial.backupKey), first)
        XCTAssertEqual(defaults.data(forKey: next.backupKey), second)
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
                try SharedDefaults.recoverCustomNetworks(recovery, in: defaults) {
                    validations += 1
                    if validations == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                }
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
        XCTAssertEqual(defaults.data(forKey: recovery.backupKey), original)
    }

    func testPartiallyCorruptArchiveSalvagesValidRecordsAndRepairsOnInsertion() throws {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let valid = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(
                customNetwork(chainId: 64_240, rpcURLs: ["https://rpc.example"])
            )
        )
        let archive = try JSONSerialization.data(withJSONObject: [
            valid,
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ])
        defaults.set(archive, forKey: SharedDefaults.customEthereumNetworksKey)

        let initialSnapshot = try loadedSnapshot(from: defaults)
        XCTAssertEqual(initialSnapshot.orderedEntries.map(\.chainId), [64_240])
        XCTAssertEqual(
            initialSnapshot.entriesByChainId[64_240]?.rpcURL.absoluteString,
            "https://rpc.example"
        )
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), archive)
        XCTAssertEqual(
            SharedDefaults.insertNetwork(
                customNetwork(chainId: 64_242, rpcURLs: ["https://second.example"]),
                to: defaults
            ),
            .inserted
        )
        XCTAssertEqual(try storedNetworks(in: defaults).map(\.chainId), ["0xfaf0", "0xfaf2"])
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
        guard case .loaded(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(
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

        result.withLock { $0 = .corrupt }
        guard case .corrupt = cache.refreshSnapshot() else { return XCTFail("Expected corrupt storage status") }
        XCTAssertTrue(cache.snapshot().orderedEntries.isEmpty)

        result.withLock { $0 = .loaded(snapshot) }
        guard case .loaded(let recovered) = cache.refreshSnapshot() else { return XCTFail("Expected a fresh recovered snapshot") }
        XCTAssertNotNil(recovered.entriesByChainId[64_240])
        XCTAssertNotNil(cache.snapshot().entriesByChainId[64_240])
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
        guard case .loaded(let snapshot) = SharedDefaults.loadCustomNetworkSnapshotResult(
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

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNetworkRepairTests: StoredRequestTestCase {
    func testDamagedCustomNetworkResetRecordIsRebuiltOnceAndAllowsLaterRepair() async throws {
        let url = rootURL.appendingPathComponent("custom-network-reset.state")
        func committedID() throws -> UUID {
            let record = try PropertyListDecoder().decode(ExtensionRequestStoreFiles.CustomNetworkReset.self, from: Data(contentsOf: url))
            guard case .committed(let id?) = record else { throw Failure.expectedValue }
            return id
        }
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 80_360, host: "bundled.example", chainId: "0xa4b1")
        let bundled = try await removalSnapshot(host: "bundled.example")
        for (index, damaged) in [Data([0xff]), Data(repeating: 0, count: 1_025)].enumerated() {
            let grant = try await grantAuthority(account, id: 80_361 + index, host: "custom\(index).example", chainId: "0xa")
            try damaged.write(to: url, options: .atomic)
            let key = grant.request.configurationKey
            guard case .snapshot(let repaired) = networkRepairStore().configurationSnapshot(configurationKey: key, profileIdentifier: nil)
            else { return XCTFail("A damaged reset record must allow profile recovery") }
            let id = try committedID()
            XCTAssertEqual(repaired.ethereumChainId, "0x1")
            XCTAssertEqual(repaired.ethereumAccount, account)
            let retained = try await removalSnapshot(host: "bundled.example")
            XCTAssertEqual(retained.ethereumChainId, bundled.ethereumChainId)
            XCTAssertEqual(retained.ethereumAccount, account)
            XCTAssertEqual(retained.version, bundled.version)
            XCTAssertEqual(try committedID(), id)
            try networkRepairStore().performCustomNetworkRecovery { try $0() }
            XCTAssertNotEqual(try committedID(), id)
        }
    }

    func testUnavailableCustomNetworkResetRecordRemainsIntactForRetry() async throws {
        let url = rootURL.appendingPathComponent("custom-network-reset.state")
        try networkRepairStore().performCustomNetworkRecovery { try $0() }
        let grant = try await grantAuthority(authorityTestAccount(), id: 80_363, chainId: "0xa")
        let reset = try Data(contentsOf: url)
        let profile = try Data(contentsOf: defaultProfileURL)
        let unavailable = networkRepairStore(configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { file, limit in file == url ? .unavailable : read(file, limit) }
        })
        let key = grant.request.configurationKey
        guard case .unavailable = unavailable.configurationSnapshot(configurationKey: key, profileIdentifier: nil)
        else { return XCTFail("An I/O error must not trigger a reset") }
        XCTAssertThrowsError(try unavailable.performCustomNetworkRecovery { _ in XCTFail("Unexpected repair") })
        XCTAssertEqual(try Data(contentsOf: url), reset)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), profile)
        guard case .snapshot(let retried) = networkRepairStore().configurationSnapshot(configurationKey: key, profileIdentifier: nil)
        else { return XCTFail("Expected unchanged configuration after retry") }
        XCTAssertEqual(retried.ethereumChainId, "0xa")
        XCTAssertEqual(retried.ethereumAccount, authorityTestAccount())
    }

    func testCustomNetworkRepairResetsOnlyCustomSelectionsAcrossProfiles() async throws {
        let account = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: account.walletID, coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let dormant = UUID()
        let grant = try await grantAuthority(account, id: 80_340, chainId: "0xa")
        _ = try await grantAuthority(solana, id: 80_341)
        _ = try await grantAuthority(account, id: 80_342, host: "bundled.example", chainId: "0xa4b1")
        _ = try await grantAuthority(account, id: 80_343, profileIdentifier: dormant, chainId: "0xa")
        let signing = try await admittedSigning(account, id: 80_344)
        let custom = try await removalSnapshot()
        let bundled = try await removalSnapshot(host: "bundled.example")
        XCTAssertEqual(custom.ethereumChainId, "0xa")
        XCTAssertEqual(bundled.ethereumChainId, "0xa4b1")

        for profile in [nil, dormant] as [UUID?] {
            let tokens = try XCTUnwrap(networkRepairStore().takeNotifications(profileIdentifier: profile)).map(\.token)
            XCTAssertEqual(networkRepairStore().acknowledgeConfigurationNotifications(tokens, profileIdentifier: profile), .persisted)
        }
        let dormantBytes = try Data(contentsOf: profileURL(dormant))
        try networkRepairStore().performCustomNetworkRecovery { try $0() }
        guard case .available(_, true) = networkRepairStore().listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("Recovery must discover the reset without a page reload")
        }
        let current = try await removalSnapshot()
        XCTAssertEqual(current.ethereumChainId, "0x1")
        XCTAssertEqual(current.ethereumAccount, account)
        XCTAssertEqual(current.solanaAccount, solana)
        XCTAssertGreaterThan(current.version.revisions.ethereum, custom.version.revisions.ethereum)
        XCTAssertEqual(current.version.revisions.solana, custom.version.revisions.solana)
        let retained = try await removalSnapshot(host: "bundled.example")
        XCTAssertEqual(retained.ethereumChainId, bundled.ethereumChainId)
        XCTAssertEqual(retained.version, bundled.version)
        let interrupted = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((interrupted.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        let batch = try XCTUnwrap(networkRepairStore().takeNotifications(includeRetries: false))
        XCTAssertEqual(batch.map(\.configurationKey), [grant.request.configurationKey])
        XCTAssertEqual(networkRepairStore().acknowledgeConfigurationNotifications(batch.map(\.token), profileIdentifier: nil), .persisted)
        let repeated = try await removalSnapshot()
        XCTAssertEqual(repeated.version, current.version)
        XCTAssertEqual(networkRepairStore().takeNotifications(), [])

        XCTAssertEqual(try Data(contentsOf: profileURL(dormant)), dormantBytes)
        guard case .snapshot(let restored) = networkRepairStore().configurationSnapshot(
            configurationKey: grant.request.configurationKey, profileIdentifier: dormant
        ) else { return XCTFail("Expected a recovered dormant profile") }
        XCTAssertEqual(restored.ethereumChainId, "0x1")
        XCTAssertEqual(restored.ethereumAccount, account)
        XCTAssertEqual(networkRepairStore().takeNotifications(profileIdentifier: dormant)?.map(\.configurationKey),
                       [grant.request.configurationKey])
    }

    func testDormantProfileAppliesNetworkRepairAfterLedgerLossAndCorruption() async throws {
        let account = authorityTestAccount()
        let dormant = [UUID(), UUID()]
        for (index, profile) in dormant.enumerated() {
            _ = try await grantAuthority(account, id: 80_346 + index, profileIdentifier: profile, chainId: "0xa")
        }
        try networkRepairStore().performCustomNetworkRecovery { try $0() }
        _ = try await grantAuthority(account, id: 80_348, host: "readded.example", chainId: "0xa")
        for (index, profile) in dormant.enumerated() {
            if index == 0 { try FileManager.default.removeItem(at: revocationLedgerURL) }
            else { try Data([0xff]).write(to: revocationLedgerURL) }
            guard case .snapshot(let reset) = networkRepairStore().configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: profile
            ), case .snapshot(let readded) = networkRepairStore().configurationSnapshot(
                configurationKey: "https://readded.example", profileIdentifier: nil
            ) else { return XCTFail("Expected the profiles to recover independently of the ledger") }
            XCTAssertEqual(reset.ethereumChainId, "0x1")
            XCTAssertNil(reset.ethereumAccount)
            XCTAssertEqual(readded.ethereumChainId, "0xa")
        }
    }

    func testCustomNetworkRepairRejectsResolvedSwitchAndMatchingAdditionBeforeCommit() async throws {
        let definition = EthereumNetworkFromDapp(
            chainId: "0xfaf0", rpcUrls: ["https://custom.example/rpc"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUS"), chainName: "Custom Network"
        )
        let custom = try XCTUnwrap(CustomNetworkSnapshot(records: [definition]).orderedEntries.first?.resolvedNetwork)
        let available = LockedTestValue(true)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }, fileIO: approvalStoreIO(directoryBoundary: rootURL),
            resolveImmediate: { resolution, request in
                resolution.response(for: request, networkResolver: { id in
                    if id == custom.network.chainId { return available.value ? .resolved(custom) : .unknown }
                    return AuthorityTestNetworks.resolver.resolution(chainId: id)
                }, customDefinitionResult: { _ in available.value ? .matching : .unavailable })
            }
        ))
        bridge = ExtensionBridge(store: store)
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 80_350)
        let initial = try await removalSnapshot()
        let signing = try await admittedSigning(account, id: 80_351)

        func resolve(_ method: SafariRequest.Ethereum.Method, id: Int, host: String, target: String, claimed: Bool = false)
            async throws -> (handle: RequestHandle, completion: ExtensionRequestExecution.ResolvedImmediateCompletion) {
            var raw = try makeFixture(id: id, name: method.rawValue, host: host).ingress.canonicalPayload.json
            var parameters: [String: Any] = ["chainId": target]
            if method == .addEthereumChain {
                parameters = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(definition)) as? [String: Any])
            }
            raw["body"] = ["address": "", "chainId": "0x1", "object": parameters]
            let fixture = try authorityFixture(raw)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let step: ExtensionRequestExecution.ImmediateCompletionStep
            if claimed {
                let claim = try approvalClaim(store.execution.claim(handle: handle))
                XCTAssertTrue(claim.adoptForExecution())
                step = store.execution.beginImmediateCompletion(claim: claim, resolution: .ethereumChain(target))
            } else {
                step = store.execution.beginImmediateCompletion(handle: handle, expectedBinding: nil, resolution: .ethereumChain(target))
            }
            guard case .needsResolution(let pending) = step,
                  let resolved = try await store.execution.resolveImmediateCompletion(pending) else { throw Failure.expectedValue }
            return (handle, resolved)
        }

        let switching = try await resolve(.switchEthereumChain, id: 80_352, host: "wallet.example", target: definition.chainId)
        let adding = try await resolve(.addEthereumChain, id: 80_353, host: "wallet.example", target: definition.chainId, claimed: true)
        let bundled = try await resolve(.switchEthereumChain, id: 80_354, host: "bundled.example", target: "0xa")
        let committed = try await resolve(.switchEthereumChain, id: 80_355, host: "committed.example", target: definition.chainId)
        XCTAssertEqual(store.execution.commitImmediateCompletion(committed.completion), .persisted)
        try store.performCustomNetworkRecovery { beforeReset in
            try beforeReset()
            available.value = false
        }

        XCTAssertEqual(store.execution.commitImmediateCompletion(switching.completion), .ownershipLost)
        XCTAssertNotEqual(store.execution.commitImmediateCompletion(adding.completion), .retryablePersistenceFailure)
        for handle in [switching.handle, adding.handle] {
            let result = try await deliveredAuthority(handle)
            XCTAssertEqual((result.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        let current = try await removalSnapshot()
        XCTAssertEqual(current.ethereumChainId, "0x1")
        XCTAssertEqual(current.version, initial.version)
        XCTAssertEqual(current.ethereumAccount, account)
        XCTAssertTrue(store.authorityIsCurrent(handle: signing.handle))
        XCTAssertEqual(store.execution.commitImmediateCompletion(bundled.completion), .persisted)
        let retained = try await removalSnapshot(host: "bundled.example")
        XCTAssertEqual(retained.ethereumChainId, "0xa")
        let completed = try await deliveredAuthority(committed.handle)
        XCTAssertTrue(completed.response["result"] is NSNull)
        let reset = try await removalSnapshot(host: "committed.example")
        XCTAssertEqual(reset.ethereumChainId, "0x1")
    }

    func testFailedCustomNetworkRepairPreservesSelections() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 80_345, chainId: "0xa")
        let signing = try await admittedSigning(authorityTestAccount(), id: 80_349)
        let original = try storedRevocationLedger()
        let before = try await removalSnapshot()
        let failing = removalStore { io in io.replace = { _, _ in throw Failure.injectedWrite } }
        XCTAssertThrowsError(try failing.performCustomNetworkRecovery { beforeReset in
            try beforeReset()
            XCTFail("The network archive must stay intact if the reset cannot be published")
        })

        let suite = "org.lil.wallet.tests.failed-repair." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let damaged = Data([0x7b])
        defaults.set(damaged, forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        let publications = LockedTestValue(0)
        let store = networkRepairStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                guard publications.increment() == 1 else { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })
        var syncs = 0
        XCTAssertThrowsError(try store.performCustomNetworkRecovery { beforeReset in
            try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, synchronizeDefaults: { storage in
                syncs += 1
                return syncs < 3 && storage.synchronize()
            }, beforeReset: beforeReset, validateAccess: {})
        })
        XCTAssertEqual(syncs, 4)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), damaged)
        let reopened = networkRepairStore(archiveWasCleared: {
            try SharedDefaults.customNetworkArchiveWasCleared(in: defaults)
        }, configureIO: { io in io.replace = { _, _ in throw Failure.injectedWrite } })
        guard case .snapshot(let after) = reopened.configurationSnapshot(
            configurationKey: signing.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("A failed reset must leave the existing selection readable") }
        XCTAssertEqual(try storedRevocationLedger(), original)
        XCTAssertEqual(after.version, before.version)
        XCTAssertEqual(after.ethereumChainId, before.ethereumChainId)
        XCTAssertTrue(reopened.authorityIsCurrent(handle: signing.handle))
    }

    func testInterruptedNetworkRepairFinishesOnlyAfterDurableArchiveClear() async throws {
        let grant = try await grantAuthority(authorityTestAccount(), id: 80_356, chainId: "0xa")
        let suite = "org.lil.wallet.tests.interrupted-repair." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data([0x7b]), forKey: SharedDefaults.customEthereumNetworksKey)
        let recovery = try XCTUnwrap(SharedDefaults.prepareCustomNetworkRecovery(from: defaults, validateAccess: {}))
        let publications = LockedTestValue(0)
        let interrupted = networkRepairStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                guard publications.increment() == 1 else { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })
        try interrupted.performCustomNetworkRecovery { beforeReset in
            try SharedDefaults.recoverCustomNetworks(recovery, in: defaults, beforeReset: beforeReset, validateAccess: {})
        }
        XCTAssertEqual(publications.value, 2)
        let key = grant.request.configurationKey
        guard case .unavailable = networkRepairStore().configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("An unreadable archive must not decide a pending reset")
        }
        let reopened = networkRepairStore(archiveWasCleared: {
            try SharedDefaults.customNetworkArchiveWasCleared(in: defaults)
        })
        guard case .snapshot(let reset) = reopened.configurationSnapshot(configurationKey: key, profileIdentifier: nil),
              case .snapshot(let again) = networkRepairStore().configurationSnapshot(configurationKey: key, profileIdentifier: nil)
        else { return XCTFail("A committed archive reset must be recovered on the next read") }
        XCTAssertEqual(reset.ethereumChainId, "0x1")
        XCTAssertEqual(again.version, reset.version)
    }
}

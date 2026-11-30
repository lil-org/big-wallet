import Foundation
import Security
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class RuntimeCompositionTests: XCTestCase {
    func testLegacyOwnerRetriesUnavailablePreferencesAndCompletesOnlyOnce() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let reads = Mutex(0)
        let defaults = Defaults(storage: storage, migration: .owner {
            let attempt = reads.withLock { $0 += 1; return $0 }
            return attempt == 1 ? nil : [:]
        })
        try defaults.withStorage { _ in }
        XCTAssertFalse(storage.bool(forKey: "didMigrateLegacyDefaults"))
        for _ in 0..<2 { try defaults.withStorage { _ in } }
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertTrue(storage.bool(forKey: "didMigrateLegacyDefaults"))

        let later = Defaults(storage: storage, migration: .owner {
            XCTFail("Completed migration read legacy preferences again")
            return ["walletsAndAccountsNames": ["wallet": "Saved name"]]
        })
        try later.withStorage { XCTAssertTrue(Defaults.readNames(from: $0).isEmpty) }
    }

    func testLegacyOwnerCompletesAnEmptyMigration() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let helper = Defaults(storage: storage, migration: .observer)
        for _ in 0..<3 {
            try helper.withStorage { XCTAssertTrue(helper.mayImportLegacyNames(from: $0)) }
        }
        XCTAssertFalse(storage.bool(forKey: "didMigrateLegacyDefaults"))

        let owner = Defaults(storage: storage, migration: .owner { [:] },
                             onLegacyNamesMigrated: { XCTFail("An empty migration announced a label change") })
        try owner.withStorage { _ in }
        XCTAssertTrue(storage.bool(forKey: "didMigrateLegacyDefaults"))
        try helper.withStorage { XCTAssertFalse(helper.mayImportLegacyNames(from: $0)) }
    }

    func testOwnerRefreshRetriesUnavailableLegacyNamesWhileShowingSharedLabels() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Defaults.writeNames(["current": "Shared"], to: fixture.preferences)
        let available = Mutex(false)
        let owner = Defaults(storage: fixture.preferences, migration: .owner {
            available.withLock { $0 } ? ["walletsAndAccountsNames": ["older": "Legacy"]] : nil
        })
        let metadata = WalletsMetadataService(preferences: owner)
        let current = WalletSnapshot(id: "current", isMnemonic: true, accounts: [])
        let older = WalletSnapshot(id: "older", isMnemonic: true, accounts: [])

        await metadata.reload()
        XCTAssertEqual(metadata.getWalletName(wallet: current), "Shared")
        XCTAssertNil(metadata.getWalletName(wallet: older))
        XCTAssertFalse(metadata.namesReadPending)
        available.withLock { $0 = true }
        await metadata.reload()
        XCTAssertEqual(metadata.getWalletName(wallet: current), "Shared")
        XCTAssertEqual(metadata.getWalletName(wallet: older), "Legacy")
        XCTAssertFalse(metadata.namesReadPending)
    }

    func testOwnerMigrationRefreshesAnAlreadyOpenHelperAfterUnlockingNames() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let storage = fixture.preferences
        let helper = Defaults(storage: storage, fileLock: Defaults.namesLock(in: fixture.root), migration: .observer)
        try helper.withStorage { XCTAssertTrue(Defaults.readNames(from: $0).isEmpty) }

        let refreshed = Mutex([[String: String]]())
        let owner = Defaults(storage: storage, fileLock: Defaults.namesLock(in: fixture.root),
                             migration: .owner { ["walletsAndAccountsNames": ["wallet": "Savings"]] },
                             onLegacyNamesMigrated: {
            do {
                let names = try helper.withStorage { Defaults.readNames(from: $0) }
                refreshed.withLock { $0.append(names) }
            } catch { XCTFail("Helper could not read migrated labels: \(error)") }
        })
        XCTAssertThrowsError(try owner.withStorage { _ in throw Defaults.StorageError.unavailable })
        try owner.withStorage { _ in }
        XCTAssertEqual(refreshed.withLock { $0 }, [["wallet": "Savings"]])
    }

    func testTransportMaterializesApprovalWithoutWalletOrVaultStorage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runtime = NativeTransportRuntime(composition: fixture.composition,
            solanaEndpoints: AuthorityTestSolanaEndpoints())
        let origin = "https://runtime.example"
        guard case .snapshot(let authority) = await runtime.requests.configurationSnapshot(
            configurationKey: origin, profileIdentifier: nil) else { return XCTFail("Expected authority") }
        let raw: [String: Any] = [
            "id": 1, "name": "requestAccounts", "provider": "ethereum", "body": ["address": ""],
            "host": "runtime.example", "configurationKey": origin,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(Date().addingTimeInterval(150).timeIntervalSince1970 * 1_000),
            "workflowVersion": ExtensionBridge.workflowVersion, "authority": authority.version.json,
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner),
              case .accepted(let handle, _, _, _, _) = await runtime.requests.enqueue(ingress: ingress, profileIdentifier: nil)
        else { return XCTFail("Expected admission") }
        let result = await runtime.admission.materialize(handle: handle)
        XCTAssertEqual(result, .approvalRequired)
        guard case .found(let snapshot) = await runtime.requests.load(handle: handle) else {
            return XCTFail("Expected retained approval")
        }
        XCTAssertEqual(snapshot.phase, .queued)
    }

    func testPopupConstructsOneVaultAndMetadataReaderWithoutManagement() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let spy = ConstructionSpy(preferences: fixture.preferences)
        var dependencies = PopupAuthorityRuntime.Dependencies()
        dependencies.makeVault = { _, _ in spy.makeVault() }
        dependencies.makeMetadata = spy.makeMetadata
        let runtime = PopupAuthorityRuntime(composition: fixture.composition,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting(),
            preparation: .init(prepare: { _, _, _ in AsyncThrowingStream { $0.finish() } },
                preflight: { _, _ in .unavailable(.init(info: nil, nextBaseFee: nil)) }),
            dependencies: dependencies)
        let first = runtime.makePopupApprovalAuthority(approvalSubjectTitle: { _ in "Approve" }, loadTransactionContext: { _ in nil })
        let second = runtime.makePopupApprovalAuthority(approvalSubjectTitle: { _ in "Approve" }, loadTransactionContext: { _ in nil })
        XCTAssertFalse(first === second)
        XCTAssertEqual(spy.constructed, ["metadata", "vault"])
    }

    func testApplicationConstructsOnlyItsPlatformManagementServices() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let spy = ConstructionSpy(preferences: fixture.preferences)
        var dependencies = WalletManagementServices.Dependencies()
        dependencies.makeKeychain = spy.makeKeychain
        dependencies.makeMetadata = spy.makeMetadata
        dependencies.notifications = .init(postLocalChange: {}, postMutation: {}, startObserving: { _, _ in },
            stopObserving: { _ in }, isExternalChange: { _ in false })
#if os(macOS)
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
        XCTAssertEqual(spy.constructed, ["keychain", "metadata"])
#else
        dependencies.makeVault = { _, _ in spy.makeVault() }
        dependencies.makeIntegrityKeyStore = spy.makeIntegrityKeyStore
        dependencies.vaultHostDefaults = fixture.preferences
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies)
        XCTAssertEqual(spy.constructed, ["keychain", "metadata", "vault", "integrity"])
#endif
        XCTAssertEqual(runtime.wallets.loadState, .idle)
    }

    func testRenameRequiresCurrentTargetAndAccessRegardlessOfUnrelatedCorruption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet"), reader.walletAttributes(id: "broken")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture,
                             "broken": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let originalWallets = reader.walletData
        let keychain = Keychain(copyMatching: reader.copyMatching,
            add: { _, _ in XCTFail("Rename added a Keychain item"); return errSecParam },
            update: { _, _ in XCTFail("Rename updated a Keychain item"); return errSecParam },
            delete: { _ in XCTFail("Rename deleted a Keychain item"); return errSecParam })
        var dependencies = WalletManagementServices.Dependencies()
        dependencies.makeKeychain = { keychain }
        dependencies.makeMetadata = { WalletsMetadataService(preferences: Defaults(storage: fixture.preferences)) }
        dependencies.notifications = .init(postLocalChange: {}, postMutation: {}, startObserving: { _, _ in },
            stopObserving: { _ in }, isExternalChange: { _ in false })
#if os(macOS)
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
#else
        dependencies.makeVault = { _, _ in SafariApprovalVault(fileURL: nil) }
        dependencies.makeIntegrityKeyStore = { UnusedIntegrityStore() }
        dependencies.vaultHostDefaults = fixture.preferences
        let runtime = AuthorityRuntime(composition: fixture.composition, management: dependencies)
#endif
        await assertWalletReload(runtime.wallets)
        await runtime.wallets.waitForNamesReload()
        let wallet = try XCTUnwrap(runtime.wallets.currentWallet(id: "wallet"))
        let account = try XCTUnwrap(wallet.accounts.first)
        let challenge = runtime.credentials.makeWalletAccessChallenge()
        defer { challenge.invalidate() }
        let grant = try XCTUnwrap(runtime.credentials.verify(
            password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword, as: UTF8.self), challenge: challenge))
        let access = try XCTUnwrap(runtime.credentials.accessSession(authorization: grant))
        defer { access.invalidate() }

        try await runtime.rename(wallet, to: "Savings", access: access)
        try await runtime.rename(wallet, account: account, to: "Daily", access: access)
        XCTAssertEqual(runtime.metadata.getWalletName(wallet: wallet), "Savings")
        XCTAssertEqual(runtime.metadata.getAccountName(walletId: wallet.id, account: account), "Daily")
        XCTAssertEqual(reader.walletData, originalWallets)
        reader.walletData["broken"] = Data("invalid".utf8)
        await assertWalletReload(runtime.wallets, succeeds: false)
        XCTAssertTrue(runtime.wallets.canExport(wallet))
        XCTAssertFalse(runtime.wallets.canEdit(wallet))
        XCTAssertTrue(runtime.wallets.canRename(wallet))
        XCTAssertTrue(runtime.wallets.canRename(wallet, account: account))
        try await runtime.rename(wallet, to: "Recovery wallet", access: access)
        try await runtime.rename(wallet, account: account, to: "Recovery account", access: access)
        XCTAssertEqual(runtime.metadata.getWalletName(wallet: wallet), "Recovery wallet")
        XCTAssertEqual(runtime.metadata.getAccountName(walletId: wallet.id, account: account), "Recovery account")
        let savedNames = Defaults.readNames(from: fixture.preferences)
        XCTAssertEqual(reader.walletData[wallet.id], originalWallets[wallet.id])
        XCTAssertEqual(reader.walletData["broken"], Data("invalid".utf8))

        reader.walletData = originalWallets
        await assertWalletReload(runtime.wallets)
        await runtime.wallets.waitForNamesReload()
        try await runtime.rename(wallet, to: "Recovery wallet", access: access)

        for replacement in [nil, Data("corrupt target".utf8), WalletCoreProxyTestVectors.ownedMnemonicWalletJSON] as [Data?] {
            reader.walletData[wallet.id] = replacement
            _ = await runtime.wallets.reloadFromStore()
            XCTAssertFalse(runtime.wallets.canRename(wallet))
            XCTAssertFalse(runtime.wallets.canRename(wallet, account: account))
            for target in [nil, account] as [WalletAccount?] {
                do {
                    try await runtime.rename(wallet, account: target, to: "Rejected", access: access)
                    XCTFail("Rename accepted a deleted, corrupt, or replaced target")
                } catch WalletKeyStoreError.accountNotFound {}
            }
            XCTAssertEqual(Defaults.readNames(from: fixture.preferences), savedNames)
            XCTAssertEqual(reader.walletData[wallet.id], replacement)
            XCTAssertEqual(reader.walletData["broken"], originalWallets["broken"])
        }

        reader.walletData = originalWallets
        access.invalidate()
        for target in [nil, account] as [WalletAccount?] {
            do {
                try await runtime.rename(wallet, account: target, to: "Rejected", access: access)
                XCTFail("Rename accepted invalid access")
            } catch WalletCredentialError.authorizationUnavailable {}
        }
        XCTAssertEqual(Defaults.readNames(from: fixture.preferences), savedNames)
        XCTAssertEqual(reader.walletData, originalWallets)
        XCTAssertEqual(reader.passwordData, WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword)
    }

    func testNetworkRecoveryUsesInjectedStorageAndRequiresCurrentAccess() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = fixture.preferences
        let original = Data([0x7b])
        storage.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        let calls = Mutex([String]())
        var compositionDependencies = fixture.composition.dependencies
        compositionDependencies.networkRecovery = CustomNetworkRecoveryOperations(prepare: { validate in
            calls.withLock { $0.append("prepare") }
            return try SharedDefaults.prepareCustomNetworkRecovery(from: storage, validateAccess: validate)
        }, recover: { recovery, validate in
            calls.withLock { $0.append("recover") }
            try SharedDefaults.recoverCustomNetworks(recovery, in: storage, validateAccess: validate)
        })
        compositionDependencies.invalidateCache = { calls.withLock { $0.append("invalidate") } }
        let composition = AuthorityComposition(configuration: fixture.composition.configuration, dependencies: compositionDependencies)
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = Data("network recovery password".utf8)
        let keychain = Keychain(copyMatching: reader.copyMatching)
        var management = WalletManagementServices.Dependencies()
        management.makeKeychain = { keychain }
        management.makeMetadata = { WalletsMetadataService(storage: storage) }
#if os(macOS)
        let runtime = AuthorityRuntime(composition: composition, management: management,
            solanaEndpoints: AuthorityTestSolanaEndpoints(), broadcaster: RejectingBroadcastForTesting())
#else
        management.makeVault = { _, _ in SafariApprovalVault(fileURL: nil) }
        management.makeIntegrityKeyStore = { UnusedIntegrityStore() }
        management.vaultHostDefaults = storage
        let runtime = AuthorityRuntime(composition: composition, management: management)
#endif
        let challenge = runtime.credentials.makeWalletAccessChallenge()
        defer { challenge.invalidate() }
        let grant = try XCTUnwrap(runtime.credentials.verify(password: "network recovery password", challenge: challenge))
        let access = try XCTUnwrap(runtime.credentials.accessSession(authorization: grant))
        let prepared = try await runtime.prepareCustomNetworkRecovery(access: access)
        let recovery = try XCTUnwrap(prepared)
        try await runtime.recoverCustomNetworks(recovery, access: access)
        XCTAssertEqual(storage.data(forKey: recovery.backupKey), original)
        XCTAssertEqual(storage.data(forKey: SharedDefaults.customEthereumNetworksKey), Data("[]".utf8))
        XCTAssertEqual(calls.withLock { $0 }, ["prepare", "recover", "invalidate"])

        storage.set(original, forKey: SharedDefaults.customEthereumNetworksKey)
        access.invalidate()
        do {
            _ = try await runtime.prepareCustomNetworkRecovery(access: access)
            XCTFail("Recovery preparation accepted expired access")
        } catch WalletCredentialError.authorizationUnavailable {}
        do {
            try await runtime.recoverCustomNetworks(recovery, access: access)
            XCTFail("Recovery accepted expired access")
        } catch WalletCredentialError.authorizationUnavailable {}
        XCTAssertEqual(calls.withLock { $0 }, ["prepare", "recover", "invalidate"])
        XCTAssertEqual(storage.data(forKey: SharedDefaults.customEthereumNetworksKey), original)
    }

    @MainActor
    private struct Fixture {
        let suite: String
        let root: URL
        let preferences: UserDefaultsPreferenceStorage
        let composition: AuthorityComposition

        init() throws {
            suite = "RuntimeComposition.\(UUID().uuidString)"
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            preferences = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            var dependencies = AuthorityComposition.Dependencies()
            dependencies.customSnapshot = { .empty }
            dependencies.freshCustomSnapshot = { .loaded(.empty) }
            dependencies.definitionResult = { _ in .unavailable }
            dependencies.insertNetwork = { _ in .unavailable }
            dependencies.invalidateCache = {}
            composition = AuthorityComposition(configuration: .init(catalog: nil, catalogOwnedChainIds: [],
                storage: .init(containerURL: root), messages: .testingEnglish), dependencies: dependencies)
        }

        func remove() {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private final class ConstructionSpy {
        let preferences: UserDefaultsPreferenceStorage
        var constructed = [String]()

        init(preferences: UserDefaultsPreferenceStorage) { self.preferences = preferences }

        func makeKeychain() -> Keychain {
            constructed.append("keychain")
            return Keychain(copyMatching: { _, _ in XCTFail("Construction read wallet credentials"); return -25300 })
        }

        func makeMetadata() -> WalletsMetadataService {
            constructed.append("metadata")
            return WalletsMetadataService(storage: preferences)
        }

        func makeVault() -> SafariApprovalVault {
            constructed.append("vault")
            return SafariApprovalVault(fileURL: nil)
        }

        func makeIntegrityKeyStore() -> any SafariApprovalIntegrityKeyStoring {
            constructed.append("integrity")
            return UnusedIntegrityStore()
        }
    }

    private final class UnusedIntegrityStore: SafariApprovalIntegrityKeyStoring {
        func loadOrCreate() throws -> SecretBytes {
            XCTFail("Construction read vault integrity keys")
            throw CocoaError(.fileReadUnknown)
        }
    }
}

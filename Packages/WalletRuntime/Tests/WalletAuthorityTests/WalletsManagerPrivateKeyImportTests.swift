import WalletDomain
// ∅ 2026 lil org

import CryptoKit
import Foundation
import LocalAuthentication
import Synchronization
import Security
import XCTest
@testable import WalletAuthority
import WalletRuntimeTestSupport

private typealias Vectors = WalletCoreProxyTestVectors

final class WalletsManagerPrivateKeyImportTests: XCTestCase {

    private enum TestError: Error {
        case invalidPrivateKey
    }

    private let privateKeyData = Data(1...32)

    func testSolanaPrivateKeyExportUsesPhantomSecretKeyFormat() throws {
        let privateKey = try testPrivateKey()

        let exported = WalletsManager.privateKeyExportString(privateKey: privateKey, coin: .solana)
        guard let decoded = WalletCrypto.base58Decode(string: exported) else {
            XCTFail("Expected Solana private key export to be base58")
            return
        }

        XCTAssertEqual(decoded.count, 64)
        XCTAssertEqual(Data(decoded.prefix(32)), privateKeyData)
        XCTAssertEqual(Data(decoded.suffix(32)), privateKey.publicKeyData(coin: .solana))
        XCTAssertEqual(exported, Vectors.solanaSequentialSecretKeyBase58)
        XCTAssertNotEqual(exported, WalletCrypto.hexString(data: privateKeyData))
    }

    func testSolanaPrivateKeyImportAcceptsPhantomSecretKeyFormat() {
        let imported = WalletsManager.privateKeyImport(from: Vectors.solanaSequentialSecretKeyBase58)

        XCTAssertEqual(imported?.coin, .solana)
        assertPrivateKey(imported?.privateKey, equals: privateKeyData)
    }

    func testSolanaPrivateKeyImportAcceptsBase58SeedFormat() {
        let imported = WalletsManager.privateKeyImport(from: Vectors.solanaSequentialSeedBase58)

        XCTAssertEqual(imported?.coin, .solana)
        assertPrivateKey(imported?.privateKey, equals: privateKeyData)
    }

    func testSolanaPrivateKeyImportAcceptsByteArraySecretKeyFormat() {
        let imported = WalletsManager.privateKeyImport(from: Vectors.solanaSequentialSecretKeyByteArray)

        XCTAssertEqual(imported?.coin, .solana)
        assertPrivateKey(imported?.privateKey, equals: privateKeyData)
    }

    func testSolanaPrivateKeyImportAcceptsByteArraySeedAndWhitespaceSecretKeyFormats() {
        let seedByteArray = "[ " + privateKeyData.map(String.init).joined(separator: " , ") + " ]"
        let secretKeyWithWhitespace = Vectors.solanaSequentialSecretKeyByteArray
            .replacingOccurrences(of: ",", with: ", ")

        let importedSeed = WalletsManager.privateKeyImport(from: seedByteArray)
        let importedSecretKey = WalletsManager.privateKeyImport(from: secretKeyWithWhitespace)

        XCTAssertEqual(importedSeed?.coin, .solana)
        XCTAssertEqual(importedSecretKey?.coin, .solana)
        assertPrivateKey(importedSeed?.privateKey, equals: privateKeyData)
        assertPrivateKey(importedSecretKey?.privateKey, equals: privateKeyData)
    }

    func testSolanaPrivateKeyImportRejectsByteArraySecretKeyWithInvalidLength() {
        let secretKey = Data(1...33)
        let byteArrayString = "[" + secretKey.map(String.init).joined(separator: ",") + "]"

        XCTAssertNil(WalletsManager.privateKeyImport(from: byteArrayString))
    }

    func testSolanaPrivateKeyImportRejectsInvalidByteArrayValues() {
        let thirtyOneOnes = Array(repeating: "1", count: 31)
        let invalidInputs = [
            byteArrayString(["true"] + thirtyOneOnes),
            byteArrayString(["1.5"] + thirtyOneOnes),
            byteArrayString(["-1"] + thirtyOneOnes),
            byteArrayString(["256"] + thirtyOneOnes),
            byteArrayString(["\"1\""] + thirtyOneOnes),
            byteArrayString(["1"]),
            byteArrayString(Array(repeating: "1", count: 65)),
            byteArrayString(Array(repeating: "1", count: 31) + ["[]"]),
            "{}",
            "[[]]",
            "[1,]",
            "[1,2",
        ]

        for input in invalidInputs {
            XCTAssertNil(WalletsManager.privateKeyImport(from: input), "Expected invalid byte array to be rejected: \(input)")
        }
    }

    func testSolanaPrivateKeyImportRejectsMismatchedPublicKey() throws {
        let privateKey = try testPrivateKey()

        let exported = privateKey.withData { privateKeyData in
            var secretKey = privateKeyData
            defer { secretKey.resetBytes(in: 0..<secretKey.count) }
            secretKey.append(Data(repeating: 9, count: 32))
            return WalletCrypto.base58Encode(data: secretKey)
        }

        XCTAssertNil(WalletsManager.privateKeyImport(from: exported))
    }

    func testSolanaPrivateKeyImportRejectsByteArraySecretKeyWithMismatchedPublicKey() {
        var mismatchedSecretKey = privateKeyData
        mismatchedSecretKey.append(Data(repeating: 7, count: 32))
        let byteArrayString = "[" + mismatchedSecretKey.map(String.init).joined(separator: ",") + "]"

        XCTAssertNil(WalletsManager.privateKeyImport(from: byteArrayString))
    }

    func testSolanaPrivateKeyImportRejectsBadBase58Seeds() {
        let invalidAlphabetSeed = String(repeating: "1", count: 31) + "0"

        XCTAssertNil(WalletsManager.privateKeyImport(from: "11111111111111111111111111111111"))
        XCTAssertEqual(invalidAlphabetSeed.count, 32)
        XCTAssertNil(WalletCrypto.base58Decode(string: invalidAlphabetSeed))
        XCTAssertNil(WalletsManager.privateKeyImport(from: invalidAlphabetSeed))
    }

    func testEthereumPrivateKeyExportStaysHex() throws {
        let privateKey = try testPrivateKey()

        let exported = WalletsManager.privateKeyExportString(privateKey: privateKey, coin: .ethereum)

        XCTAssertEqual(exported, WalletCrypto.hexString(data: privateKeyData))
    }

    func testEthereumPrivateKeyImportStaysHex() {
        let privateKeyData = Data(1...32)
        let imported = WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: privateKeyData))

        XCTAssertEqual(imported?.coin, .ethereum)
        assertPrivateKey(imported?.privateKey, equals: privateKeyData)
    }

    func testEthereumPrivateKeyImportRejectsInvalidHexKeys() {
        XCTAssertNil(WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: Vectors.zeroPrivateKey)))
        XCTAssertNil(WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: Data(repeating: 1, count: 31))))
        XCTAssertNil(WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: Data(repeating: 1, count: 33))))
        XCTAssertNil(WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: Vectors.secp256k1PrivateKeyAtCurveOrder)))
        XCTAssertNil(WalletsManager.privateKeyImport(from: WalletCrypto.hexString(data: Vectors.secp256k1PrivateKeyAboveCurveOrder)))
        XCTAssertNil(WalletsManager.privateKeyImport(from: "0X" + WalletCrypto.hexString(data: privateKeyData)))
    }

    func testEthereumPrivateKeyImportAcceptsBase58DecodableHexThatIsInvalidForSolana() throws {
        let input = Vectors.ethereumHexThatDecodesAsInvalidSolanaSecretBase58
        let decodedAsBase58 = try XCTUnwrap(WalletCrypto.base58Decode(string: input))
        let imported = WalletsManager.privateKeyImport(from: input)

        XCTAssertEqual(decodedAsBase58.count, 64)
        XCTAssertEqual(Data(decodedAsBase58.prefix(32)), Vectors.zeroPrivateKey)
        XCTAssertEqual(imported?.coin, .ethereum)
        assertPrivateKey(imported?.privateKey, equals: Vectors.data(hex: input))
    }

    @MainActor
    func testValidationLimitsRawUTF8BytesBeforeWhitespaceNormalization() async {
        let keychain = Keychain(
            copyMatching: { _, _ in XCTFail("Validation must not read Keychain"); return errSecParam },
            add: { _, _ in XCTFail("Validation must not add Keychain items"); return errSecParam },
            update: { _, _ in XCTFail("Validation must not update Keychain items"); return errSecParam },
            delete: { _ in XCTFail("Validation must not delete Keychain items"); return errSecParam }
        )
        let manager = WalletsManager(keychain: keychain)
        let mnemonic = Vectors.walletCoreJSONMnemonic
        let paddingBytes = WalletImportLimits.maximumInputBytes - mnemonic.utf8.count
        let atLimit = String(repeating: " ", count: paddingBytes) + mnemonic
        let aboveLimit = String(repeating: " ", count: paddingBytes - 2) + mnemonic + "\u{2003}"
        XCTAssertEqual(atLimit.utf8.count, WalletImportLimits.maximumInputBytes)
        XCTAssertEqual(aboveLimit.utf8.count, WalletImportLimits.maximumInputBytes + 1)
        XCTAssertLessThan(aboveLimit.count, WalletImportLimits.maximumInputBytes)

        let accepted = await manager.validateWalletInput(atLimit)
        let rejected = await manager.validateWalletInput(aboveLimit)

        XCTAssertTrue(accepted == .valid)
        XCTAssertTrue(rejected == .inputTooLarge)
    }

    private func testPrivateKey(file: StaticString = #filePath, line: UInt = #line) throws -> WalletPrivateKey {
        guard let privateKey = WalletPrivateKey(data: privateKeyData) else {
            XCTFail("Expected valid private key", file: file, line: line)
            throw TestError.invalidPrivateKey
        }
        return privateKey
    }

    private func assertPrivateKey(_ privateKey: WalletPrivateKey?,
                                  equals expectedData: Data,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) {
        guard let privateKey else {
            XCTFail("Expected valid private key", file: file, line: line)
            return
        }

        privateKey.withData {
            XCTAssertEqual($0, expectedData, file: file, line: line)
        }
    }

    private func byteArrayString(_ values: [String]) -> String {
        return "[" + values.joined(separator: ",") + "]"
    }

}

private struct WalletSourceMutationStub: WalletSourceMutating {
    let onRevoke: @Sendable (WalletAuthorityRemoval) throws -> Void

    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        let prepared = try preparing()
        try beforeCommit()
        for removal in prepared.authorityRemovals { try onRevoke(removal) }
        return try commit(prepared.payload)
    }
}

private final class ConditionalPreferenceStorage: SharedPreferenceStorage {
    let storage: UserDefaultsPreferenceStorage
    let canSynchronize: @Sendable () -> Bool

    init(_ storage: UserDefaultsPreferenceStorage, canSynchronize: @escaping @Sendable () -> Bool) {
        self.storage = storage
        self.canSynchronize = canSynchronize
    }

    func object(forKey key: String) -> Any? { storage.object(forKey: key) }
    func dictionaryRepresentation() -> [String: Any] { storage.dictionaryRepresentation() }
    func string(forKey key: String) -> String? { storage.string(forKey: key) }
    func bool(forKey key: String) -> Bool { storage.bool(forKey: key) }
    func set(_ value: Any?, forKey key: String) { storage.set(value, forKey: key) }
    func removeObject(forKey key: String) { storage.removeObject(forKey: key) }
    func synchronize() -> Bool { canSynchronize() && storage.synchronize() }
}

private struct ObservedWalletSourceMutator: WalletSourceMutating {
    let base: any WalletSourceMutating
    var beforeTransaction: @Sendable () throws -> Void = {}
    var beforePreparation: @Sendable () -> Void = {}
    var afterTransaction: @Sendable () -> Void = {}

    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        try beforeTransaction()
        defer { afterTransaction() }
        return try base.perform(
            preparing: {
                beforePreparation()
                return try preparing()
            },
            beforeCommit: beforeCommit, commit: commit
        )
    }
}

private struct InvalidatingWalletSourceMutator: WalletSourceMutating {
    let invalidate: @Sendable () -> Void

    func perform<Payload, Result>(preparing: () throws -> PreparedWalletSourceMutation<Payload>,
                                 beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result) throws -> Result {
        let prepared = try preparing()
        try beforeCommit()
        invalidate()
        return try commit(prepared.payload)
    }
}

@MainActor
final class WalletRemovalIntegrationTests: XCTestCase {

    private enum TestError: Error {
        case cleanupFailed
    }

    func testInitialBackupCanBeExportedOnceWithinItsElapsedLifetime() async throws {
        let fixture = try makeRemovalFixture()
        let clock = TestClock()
        let manager = fixture.manager(clock: { clock.instant }) { _ in XCTFail("Creation must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        let copy = WalletSnapshot(id: wallet.id, isMnemonic: wallet.isMnemonic, accounts: wallet.accounts)
        let unbound = await manager.takeInitialBackupAuthorization(wallet: copy)
        XCTAssertNil(unbound)
        clock.setDate(.distantFuture)
        clock.advanceUptime(by: 149_000_000_000)
        let first = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let authorization = try XCTUnwrap(first)
        let second = await manager.takeInitialBackupAuthorization(wallet: wallet)
        XCTAssertNil(second)
        clock.setDate(.distantPast)
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
        defer { secret.invalidate() }
        XCTAssertTrue(secret.withText { XCTAssertTrue(WalletCrypto.isValidMnemonic(mnemonic: $0)) })
        do {
            _ = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
            XCTFail("The initial backup grant must be consumed once")
        } catch WalletsManager.Error.keychainAccessFailure {}
    }

#if os(iOS) || os(visionOS)
    func testFirstWalletBackupAfterPasswordSetupDoesNotRequireSafariPublication() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData = [:]
        fixture.keychain.passwordData = nil
        let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
        let keys = WalletRemovalFixtureVaultKeys(onRemove: {})
        let vault = SafariApprovalVault(fileURL: fixture.directory.appendingPathComponent("vault"), keyStore: keys)
        let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(), integrityKeyStore: keys,
            notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
        manager.approvalVaultHost = host
        await assertWalletReload(manager)
        let backgroundRequests = LockedTestValue(0)
        await host.start(backgroundTask: { _ in
            guard backgroundRequests.increment() == 1 else { return nil }
            return {}
        }, protectedDataDidBecomeAvailable: Notification.Name("unlocked"))
        await host.waitForReconciliation()
        XCTAssertEqual(manager.repository.validity.snapshot.verification.credential, .missing)

        let keychain = Keychain(copyMatching: fixture.keychain.copyMatching, add: { query, _ in
            let attributes = query as NSDictionary
            guard attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.password",
                  let password = attributes[kSecValueData as String] as? Data else { return errSecParam }
            fixture.keychain.passwordData = password
            return errSecSuccess
        })
        let credentials = WalletCredentials(keychain: keychain, messages: .testingEnglish,
            authorityID: manager.authorityID, vaultHost: host)
        let created = try await credentials.createPasswordIfMissing("first password")
        XCTAssertEqual(created, .created)
        await host.waitForReconciliation()
        XCTAssertGreaterThan(backgroundRequests.value, 1)
        let grant = try XCTUnwrap(credentials.verify(password: "first password", challenge: credentials.makeWalletAccessChallenge()))
        let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
        defer { access.invalidate() }
        let wallet = try await manager.createWallet(access: access)
        await host.waitForReconciliation()
        XCTAssertEqual(manager.wallets.map(\.id), [wallet.id])
        try await assertSingleUseInitialBackup(for: wallet, in: manager)
    }

    func testAdditionalWalletBackupAfterPasswordRestorationDoesNotRequireReload() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData[fixture.siblingID] = nil
        let password = try XCTUnwrap(fixture.keychain.passwordData)
        fixture.keychain.passwordData = nil
        let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
        await assertWalletReload(manager)
        let existing = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        XCTAssertTrue(manager.needsWalletCheck(existing))
        XCTAssertEqual(manager.repository.validity.snapshot.verification.credential, .missing)

        fixture.keychain.passwordData = password
        let credentials = fixture.credentials(for: manager)
        let grant = try XCTUnwrap(credentials.verify(password: String(decoding: password, as: UTF8.self),
            challenge: credentials.makeWalletAccessChallenge()))
        let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
        defer { access.invalidate() }
        let wallet = try await manager.createWallet(access: access)
        XCTAssertEqual(Set(manager.wallets.map(\.id)), [existing.id, wallet.id])
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(existing.accounts.first), wallet: existing))
        try await assertSingleUseInitialBackup(for: wallet, in: manager)
    }

    func testFailedImportAfterPasswordReplacementRefreshesExistingWallets() async throws {
        let fixture = try makeRemovalFixture()
        let password = try XCTUnwrap(fixture.keychain.passwordData)
        fixture.keychain.passwordData = Data("previous password".utf8)
        let manager = fixture.manager { _ in XCTFail("Failed import must not revoke authority") }
        await assertWalletReload(manager)
        let existing = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let account = try XCTUnwrap(existing.accounts.first)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: existing))

        fixture.keychain.passwordData = password
        let credentials = fixture.credentials(for: manager)
        let grant = try XCTUnwrap(credentials.verify(password: String(decoding: password, as: UTF8.self),
            challenge: credentials.makeWalletAccessChallenge()))
        let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
        defer { access.invalidate() }
        do {
            _ = try await manager.addWallet(input: "invalid", inputPassword: nil, access: access)
            XCTFail("Invalid input was imported")
        } catch WalletsManager.Error.invalidInput {}

        XCTAssertEqual(fixture.mutationCount, 0)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: existing))
        XCTAssertFalse(manager.needsWalletCheck(existing))
    }
#endif

    func testCreationAndImportAfterLastWalletDeletionAndPasswordReplacementWithoutSafariPublication() async throws {
        for creating in [true, false] {
            let fixture = try makeRemovalFixture()
            fixture.keychain.walletData[fixture.siblingID] = nil
            let manager = fixture.manager { _ in }
            await assertWalletReload(manager)
            let last = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            try await manager.delete(wallet: last, access: manager.accessForTesting())
            XCTAssertTrue(manager.wallets.isEmpty)

            let password = "replacement password"
            fixture.keychain.passwordData = Data(password.utf8)
            let credentials = fixture.credentials(for: manager)
            let grant = try XCTUnwrap(credentials.verify(password: password, challenge: credentials.makeWalletAccessChallenge()))
            let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
            defer { access.invalidate() }

            let wallet: WalletSnapshot
            if creating {
                wallet = try await manager.createWallet(access: access)
                try await assertSingleUseInitialBackup(for: wallet, in: manager)
            } else {
                let input = WalletCrypto.hexString(data: Vectors.onePrivateKey)
                wallet = try await manager.addWallet(input: input, inputPassword: nil, access: access)
                let exported = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet)
                XCTAssertEqual(exported, input)
            }
            XCTAssertEqual(manager.wallets.map(\.id), [wallet.id])
            XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
        }
    }

    private func assertSingleUseInitialBackup(for wallet: WalletSnapshot, in manager: WalletsManager) async throws {
        let initial = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let authorization = try XCTUnwrap(initial)
        let repeated = await manager.takeInitialBackupAuthorization(wallet: wallet)
        XCTAssertNil(repeated)
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
        defer { secret.invalidate() }
        XCTAssertTrue(secret.withText { XCTAssertTrue(WalletCrypto.isValidMnemonic(mnemonic: $0)) })
        do {
            _ = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
            XCTFail("The initial backup grant must be consumed once")
        } catch WalletsManager.Error.keychainAccessFailure {}
    }

    func testInitialBackupDecodeFailureRetiresTheDisplayedWallet() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        fixture.keychain.walletReadStatus = errSecDecode
        let grant = await manager.takeInitialBackupAuthorization(wallet: wallet)
        XCTAssertNil(grant)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)
    }

    func testInitialBackupResolvesWalletChangesBeforeOfferingRetry() async throws {
        enum Change: CaseIterable { case removed, replaced, removedWithFailedReload }
        for change in Change.allCases {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
            await assertWalletReload(manager)
            let wallet = try await manager.createWallet(access: manager.accessForTesting())
            let account = try XCTUnwrap(wallet.accounts.first)
            XCTAssertTrue(manager.canExport(wallet))
            if change == .replaced {
                fixture.keychain.walletData[wallet.id] = try XCTUnwrap(fixture.keychain.walletData[fixture.siblingID])
            } else {
                fixture.keychain.walletData[wallet.id] = nil
            }
            if change == .removedWithFailedReload {
                fixture.keychain.beforeWalletRead = { [weak fixture] id in
                    fixture?.keychain.walletReadStatus = id == wallet.id ? errSecSuccess : errSecIO
                }
            }

            let grant = await manager.takeInitialBackupAuthorization(wallet: wallet)

            XCTAssertNil(grant)
            XCTAssertFalse(manager.canExport(wallet), "\(change)")
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet), "\(change)")
            switch change {
            case .removed:
                XCTAssertTrue(manager.isStoreReady)
                XCTAssertNil(manager.currentWallet(id: wallet.id))
            case .replaced:
                let replacement = try XCTUnwrap(manager.currentWallet(id: wallet.id))
                XCTAssertFalse(replacement.hasSameAccountSource(as: wallet))
                XCTAssertTrue(manager.canExport(replacement))
            case .removedWithFailedReload:
                XCTAssertEqual(manager.loadState, .failed(.unavailable))
            }
        }
    }

#if os(iOS) || os(visionOS)
    func testInitialBackupDistinguishesPasswordLossFromInventoryFailureBeforeCollection() async throws {
        enum Observation: CaseIterable { case missingDuringSafariRead, replacedDuringReload, corruptSibling }
        for observation in Observation.allCases {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Unexpected revocation") }
            await assertWalletReload(manager)
            let credentials = fixture.credentials(for: manager)
            let password = String(decoding: try XCTUnwrap(fixture.keychain.passwordData), as: UTF8.self)
            let grant = try XCTUnwrap(credentials.verify(password: password, challenge: credentials.makeWalletAccessChallenge()))
            let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
            defer { access.invalidate() }
            let wallet = try await manager.createWallet(access: access)

            switch observation {
            case .missingDuringSafariRead:
                fixture.keychain.passwordData = nil
                do {
                    _ = try await manager.makeSafariApprovalSourceReader()()
                    XCTFail("Missing password should stop publication")
                } catch let failure as WalletRepository.InterruptedVaultRead {
                    XCTAssertTrue(failure.observation.change.credentialChanged)
                }
            case .replacedDuringReload:
                fixture.keychain.passwordData = Data("new password".utf8)
                await assertWalletReload(manager)
            case .corruptSibling:
                fixture.keychain.walletData[fixture.siblingID] = Data()
                await assertWalletReload(manager, succeeds: false)
            }
            XCTAssertEqual(credentials.permitsAuthenticatedPresentation(access), observation == .corruptSibling)
            let initial = await manager.takeInitialBackupAuthorization(wallet: wallet)
            XCTAssertNil(initial)
        }
    }
#endif

    func testInitialBackupChecksCredentialAndWalletChangesIndependently() async throws {
        enum PasswordChange: CaseIterable { case changed, missing, unavailable }
        for change in PasswordChange.allCases {
            for removed in [false, true] {
                let scenario = "Password \(change), wallet removed \(removed)"
                let fixture = try makeRemovalFixture()
                let original = try XCTUnwrap(fixture.keychain.passwordData)
                let unavailable = LockedTestValue(false)
                let read: Keychain.CopyMatching = { query, result in
                    if unavailable.value, (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.password" {
                        return errSecInteractionNotAllowed
                    }
                    return fixture.keychain.copyMatching(query, result)
                }
                let manager = fixture.transactionManager(WalletSourceMutationStub { _ in XCTFail("Unexpected revocation") }, copyMatching: read)
                await assertWalletReload(manager)
                let credentials = fixture.credentials(for: manager, copyMatching: read)
                let grant = try XCTUnwrap(credentials.verify(password: String(decoding: original, as: UTF8.self),
                    challenge: credentials.makeWalletAccessChallenge()))
                let access = try XCTUnwrap(credentials.accessSession(authorization: grant))
                defer { access.invalidate() }
                let wallet = try await manager.createWallet(access: access)
                let account = try XCTUnwrap(wallet.accounts.first)
                let revision = manager.repository.validity.snapshot.externalChangeRevision
                if removed { fixture.keychain.walletData[wallet.id] = nil }
                switch change {
                case .changed: fixture.keychain.passwordData = Data("different".utf8)
                case .missing: fixture.keychain.passwordData = nil
                case .unavailable: unavailable.value = true
                }

                let initial = await manager.takeInitialBackupAuthorization(wallet: wallet)
                XCTAssertNil(initial, scenario)
                XCTAssertEqual(credentials.permitsAuthenticatedPresentation(access), change == .unavailable, scenario)
                if removed {
                    XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet), scenario)
                    XCTAssertNil(manager.currentWallet(id: wallet.id), scenario)
                } else {
                    XCTAssertEqual(manager.repository.validity.snapshot.externalChangeRevision, revision, scenario)
                }
                unavailable.value = false
                fixture.keychain.passwordData = original
                XCTAssertEqual(credentials.validateAccess(access), change == .unavailable, scenario)
                let retry = await manager.takeInitialBackupAuthorization(wallet: wallet)
                XCTAssertNil(retry, scenario)
            }
        }
    }

    func testCopyRetiresRemovedWalletWhenFailedReloadOvertakesValidation() async throws {
        for (removedBeforeReload, cancelled) in [(false, false), (false, true), (true, false), (true, true)] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Unexpected revocation") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let account = try XCTUnwrap(wallet.accounts.first)
#if os(iOS) || os(visionOS)
            let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
#endif
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let password = try XCTUnwrap(fixture.keychain.passwordData)
            let grant = try XCTUnwrap(fixture.credentials(for: manager).verify(password: String(decoding: password, as: UTF8.self),
                challenge: challenge))
            let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            defer { secret.invalidate() }

            let entered = expectation(description: "Copy started its wallet read")
            let release = DispatchSemaphore(value: 0)
            let armed = Mutex(true)
            defer { release.signal(); fixture.keychain.beforeWalletRead = nil }
            fixture.keychain.beforeWalletRead = { [weak fixture] id in
                if id == wallet.id, armed.withLock({ value in defer { value = false }; return value }) {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
                fixture?.keychain.walletReadStatus = id == wallet.id ? errSecSuccess : errSecIO
            }
            let validation = Task { try await manager.validateCurrentExport(secret) }
            await fulfillment(of: [entered], timeout: 5)
            if removedBeforeReload { fixture.keychain.walletData[wallet.id] = nil }
            await assertWalletReload(manager, succeeds: false)
            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !removedBeforeReload)
#if os(iOS) || os(visionOS)
            XCTAssertEqual(vault.reviewCatalog() == nil, removedBeforeReload)
            XCTAssertEqual(keys.keys.isEmpty, removedBeforeReload)
#endif
            if !removedBeforeReload { fixture.keychain.walletData[wallet.id] = nil }
            if cancelled {
                validation.cancel()
                secret.invalidate()
            }
            release.signal()
            do {
                let valid = try await validation.value
                XCTAssertFalse(valid)
            } catch is CancellationError where cancelled {}

            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertFalse(manager.canExport(wallet))
#if os(iOS) || os(visionOS)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
#endif
        }
    }

    func testInitialBackupRefreshesOnceForRemovalAfterAuthorization() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        let initial = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let grant = try XCTUnwrap(initial)
        let revision = manager.repository.validity.snapshot.externalChangeRevision
        fixture.keychain.walletData[wallet.id] = nil
        do {
            _ = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            XCTFail("Initial backup accepted a removed wallet")
        } catch WalletsManager.Error.keychainAccessFailure {}
        XCTAssertNil(manager.currentWallet(id: wallet.id))
        XCTAssertEqual(manager.repository.validity.snapshot.externalChangeRevision, revision + 1)
    }

    func testCatalogFailureAndRecoveryRequireFreshExportAuthorization() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        let issued = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let initial = try XCTUnwrap(issued)
        let pendingBackup = try await manager.createWallet(access: manager.accessForTesting())
        func grant() async throws -> WalletAuthenticationGrant {
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            return try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        }
        let healthy = try await grant()
        let sibling = try XCTUnwrap(fixture.keychain.walletData[fixture.siblingID])
        fixture.keychain.walletData[fixture.siblingID] = Data()
        await assertWalletReload(manager, succeeds: false)
        let recovery = try await grant()
        fixture.keychain.walletData[fixture.siblingID] = sibling
        await assertWalletReload(manager)

        let expired = await manager.takeInitialBackupAuthorization(wallet: pendingBackup)
        XCTAssertNil(expired)
        for stale in [initial, healthy, recovery] {
            do {
                _ = try await manager.exportMnemonic(wallet: wallet, authorization: stale)
                XCTFail("An export grant survived a change in catalog health")
            } catch WalletsManager.Error.keychainAccessFailure {}
        }
        let fresh = try await grant()
        await assertWalletReload(manager)
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: fresh)
        secret.invalidate()
    }

    func testRestoringWalletBytesAfterHealthyReloadRequiresFreshExportAuthorization() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        let pendingBackup = try await manager.createWallet(access: manager.accessForTesting())
        let backup = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let initial = try XCTUnwrap(backup)
        let identity = WalletCredentialIdentity(status: { .current })
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let issued = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: identity))
        let pending = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)

        let original = fixture.keychain.walletData
        for id in [wallet.id, pendingBackup.id] {
            fixture.keychain.walletData[id] = try XCTUnwrap(original[id]) + Data([32])
        }
        await assertWalletReload(manager)
        fixture.keychain.walletData = original
        await assertWalletReload(manager)

        XCTAssertNil(pending.issueGrant(for: manager.authorityID, credentialIdentity: identity))
        let restoredBackup = await manager.takeInitialBackupAuthorization(wallet: pendingBackup)
        XCTAssertNil(restoredBackup)
        for stale in [initial, issued] {
            do {
                _ = try await manager.exportMnemonic(wallet: wallet, authorization: stale)
                XCTFail("Restoring wallet bytes revived an old export grant")
            } catch WalletsManager.Error.keychainAccessFailure {}
        }
        let fresh = try await exportMnemonicForTesting(manager: manager, wallet: wallet)
        XCTAssertTrue(WalletCrypto.isValidMnemonic(mnemonic: fresh))
    }

    func testReplayingAccountRemovalPreservesActiveAndPendingExportsWhenBytesAreUnchanged() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let original = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        try await RemovalOperation.accounts.apply(manager: manager, wallet: original)
        let saved = try XCTUnwrap(fixture.keychain.walletData[original.id])
        let wallet = try XCTUnwrap(manager.currentWallet(id: original.id))
        let identity = WalletCredentialIdentity(status: { .current })
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: identity))
        let active = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
        defer { active.invalidate() }
        let pending = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)

        try await RemovalOperation.accounts.apply(manager: manager, wallet: original)

        XCTAssertEqual(fixture.keychain.walletData[wallet.id], saved)
        let current = try await manager.validateCurrentExport(active)
        XCTAssertTrue(current)
        let authorized = try XCTUnwrap(pending.issueGrant(for: manager.authorityID, credentialIdentity: identity))
        let exported = try await manager.exportMnemonic(wallet: wallet, authorization: authorized)
        defer { exported.invalidate() }
        XCTAssertTrue(exported.withText { XCTAssertEqual($0, Vectors.walletCoreJSONMnemonic) })
    }

    func testTakingInitialBackupNearExpiryDoesNotRenewItsDeadline() async throws {
        let fixture = try makeRemovalFixture()
        let clock = TestClock()
        let manager = fixture.manager(clock: { clock.instant }) { _ in }
        await assertWalletReload(manager)
        let wallet = try await manager.createWallet(access: manager.accessForTesting())
        clock.advanceUptime(by: 149_000_000_000)
        let initial = await manager.takeInitialBackupAuthorization(wallet: wallet)
        let authorization = try XCTUnwrap(initial)
        clock.setDate(.distantPast)
        clock.advanceUptime(by: 1_000_000_000)
        do {
            _ = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
            XCTFail("Taking a grant must retain the backup's original deadline")
        } catch WalletsManager.Error.keychainAccessFailure {}
        let retry = await manager.takeInitialBackupAuthorization(wallet: wallet)
        XCTAssertNil(retry)
    }

    func testInitialBackupExpiresBeforeTakingWithOrWithoutReloadPruning() async throws {
        for reload in [false, true] {
            let fixture = try makeRemovalFixture()
            let clock = TestClock()
            let manager = fixture.manager(clock: { clock.instant }) { _ in }
            await assertWalletReload(manager)
            let wallet = try await manager.createWallet(access: manager.accessForTesting())
            clock.advanceUptime(by: 150_000_000_000)
            clock.setDate(.distantPast)
            if reload { await assertWalletReload(manager) }
            for _ in 0..<2 {
                let expired = await manager.takeInitialBackupAuthorization(wallet: wallet)
                XCTAssertNil(expired)
            }
        }
    }

    func testSecretExportGrantsExpireAtTheirOriginalElapsedDeadline() async throws {
        let fixture = try makeRemovalFixture()
        let clock = TestClock()
        let manager = fixture.manager(clock: { clock.instant }) { _ in }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let mnemonic = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let privateKey = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
        clock.setDate(.distantFuture)
        clock.advanceUptime(by: 149_000_000_000)
        let mnemonicGrant = try XCTUnwrap(mnemonic.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let privateKeyGrant = try XCTUnwrap(privateKey.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        clock.setDate(.distantPast)
        clock.advanceUptime(by: 1_000_000_000)
        do {
            _ = try await manager.exportMnemonic(wallet: wallet, authorization: mnemonicGrant)
            XCTFail("Expired mnemonic authorization must not export")
        } catch WalletsManager.Error.keychainAccessFailure {}
        do {
            _ = try await manager.exportPrivateKey(wallet: wallet, authorization: privateKeyGrant)
            XCTFail("Expired private-key authorization must not export")
        } catch WalletsManager.Error.keychainAccessFailure {}
    }

    func testEveryManagementOperationRejectsForeignInvalidatedExpiredOrChangedAccess() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Unauthorized management must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let original = fixture.keychain.walletData
        let invalidated = manager.accessForTesting()
        invalidated.invalidate()
        let now = Mutex(ContinuousClock.now)
        let expired = walletAccessForTesting(authorityID: manager.authorityID, clock: { now.withLock { $0 } })
        now.withLock { $0 += .seconds(15 * 60) }
        let status = Mutex(WalletCredentialIdentity.Status.current)
        let changed = walletAccessForTesting(authorityID: manager.authorityID, status: { status.withLock { $0 } })
        status.withLock { $0 = .changed }
        let sessions = [walletAccessForTesting(authorityID: UUID()), invalidated, expired, changed]
        let operations: [(WalletAccessSession) async throws -> Void] = [
            { _ = try await manager.createWallet(access: $0) },
            { _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: $0) },
            { try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: $0) },
            { try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: $0) },
            { try await manager.delete(wallet: wallet, access: $0) },
            { _ = try await manager.previewSession(wallet: wallet, access: $0) },
        ]
        for session in sessions {
            for operation in operations {
                do {
                    try await operation(session)
                    XCTFail("Unauthorized management was accepted")
                } catch WalletCredentialError.authorizationUnavailable {}
            }
        }
        XCTAssertEqual(fixture.keychain.walletData, original)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testAccessRevokedAtCommitPreventsEveryWalletMutation() async throws {
        for operation in 0..<5 {
            let fixture = try makeRemovalFixture()
            let active = Mutex<WalletAccessSession?>(nil)
            let manager = fixture.transactionManager(InvalidatingWalletSourceMutator {
                active.withLock { $0 }?.invalidate()
            })
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let access = manager.accessForTesting()
            active.withLock { $0 = access }
            let original = fixture.keychain.walletData
            do {
                switch operation {
                case 0: _ = try await manager.createWallet(access: access)
                case 1: _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: access)
                case 2: try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: access)
                case 3: try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: access)
                default: try await manager.delete(wallet: wallet, access: access)
                }
                XCTFail("Revoked access committed a mutation")
            } catch WalletCredentialError.authorizationUnavailable {}
            XCTAssertEqual(fixture.keychain.walletData, original)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
        }
    }

    func testWalletDeletionRetiresIdlePreviewWhileAccountMetadataEditPreservesIt() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let initial = manager.repository.validity.snapshot
        let wallet = try XCTUnwrap(manager.wallets.first)
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: wallet, access: access)

        try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: access)
        XCTAssertTrue(preview.isActive)
        try await manager.delete(wallet: wallet, access: access)

        XCTAssertFalse(preview.isActive)
        let final = manager.repository.validity.snapshot
        XCTAssertEqual(final.lastSuccessfulLoadRevision, initial.lastSuccessfulLoadRevision)
        XCTAssertEqual(final.externalChangeRevision, initial.externalChangeRevision)
        XCTAssertEqual(fixture.mutationCount, 2)
    }

    func testPostCommitPreviewChangeRefreshesInventoryEvenIfWriterIsCancelled() async throws {
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for removed in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub { _ in },
                afterTransaction: {
                    fixture.keychain.walletData[fixture.walletID] = removed ? nil : replacement
                    if removed { withUnsafeCurrentTask { $0?.cancel() } }
                }
            ))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let access = manager.accessForTesting()
            let preview = try await manager.previewSession(wallet: wallet, access: access)
            let edit = Task {
                try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: access)
            }
            try await edit.value

            XCTAssertEqual(edit.isCancelled, removed)
            XCTAssertEqual(preview.status, .invalidated)
            XCTAssertFalse(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertNotNil(manager.reviewCatalog())
            if removed {
                XCTAssertNil(manager.currentWallet(id: wallet.id))
            } else {
                let current = try XCTUnwrap(manager.currentWallet(id: wallet.id))
                XCTAssertFalse(current.hasSameAccountSource(as: wallet))
                XCTAssertEqual(current.accounts, try fixture.persistedWallet().accounts)
            }
            let final = manager.repository.validity.snapshot
            XCTAssertEqual(final.lastSuccessfulLoadRevision, final.lastMutationRevision + 1)
            XCTAssertEqual(fixture.keychain.events, ["update"])
            XCTAssertEqual(fixture.mutationCount, 1)
        }
    }

    func testFailedPostCommitRefreshPreservesEditAndBlocksRemovedSiblingAddress() async throws {
        let fixture = try makeRemovalFixture()
        let refreshing = expectation(description: "Refreshing inventory after the preview contradicted the write")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub { _ in },
            afterTransaction: { fixture.keychain.walletData[fixture.siblingID] = nil }
        ), copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true, !fixture.keychain.events.isEmpty {
                refreshing.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                return errSecIO
            }
            return fixture.keychain.copyMatching(query, result)
        })
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: sibling, access: access)
        let edit = Task {
            try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: access)
        }
        await fulfillment(of: [refreshing], timeout: 5)
        XCTAssertEqual(preview.status, .invalidated)
        XCTAssertFalse(manager.canUsePublicAccount(sibling.accounts[0], wallet: sibling))
        XCTAssertNil(manager.reviewCatalog())
        resume.signal()
        try await edit.value

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(manager.canUsePublicAccount(sibling.accounts[0], wallet: sibling))
        XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts, [wallet.accounts[0]])
        XCTAssertEqual(fixture.keychain.events, ["update"])
        XCTAssertEqual(fixture.mutationCount, 1)
    }

    func testWalletReloadAndAccountEditsDoNotSweepUnrelatedNames() async throws {
        let fixture = try makeRemovalFixture()
        let storage = MetadataPreferenceStorage()
        let original = [fixture.walletID: "Current", "orphan": "Unrelated orphan",
                        "orphan-60-m/0": "Disabled orphan account"]
        storage.set(original, forKey: "walletsAndAccountsNames")
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage))
        let manager = fixture.transactionManager(WalletSourceMutationStub { _ in }, metadata: metadata)

        await assertWalletReload(manager)
        await manager.waitForNamesReload()
        XCTAssertEqual(Defaults.readNames(from: storage), original)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: manager.accessForTesting())
        await manager.waitForNamesReload()

        XCTAssertEqual(Defaults.readNames(from: storage), original)
        XCTAssertEqual(storage.synchronizations, 1)
    }

    func testWalletDeletionDoesNotWaitForBlockedNameStorage() async throws {
        let fixture = try makeRemovalFixture()
        let root = fixture.directory
        let store = ExtensionRequestFileStore(rootURL: root, directoryBoundary: root,
            dependencies: storeDependenciesForTesting())
        let wallet = try fixture.persistedWallet()
        let sibling = WalletAccountDescriptor(walletID: fixture.siblingID, account: wallet.accounts[0])
        let origin = "https://sibling.example"
        try grant(sibling, in: store, id: 1, origin: origin)

        let readingNames = expectation(description: "Local name reload is inside the metadata transaction")
        let releaseNames = DispatchSemaphore(value: 0)
        defer { releaseNames.signal() }
        let blockNextRead = Mutex(false)
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let gated = ConditionalPreferenceStorage(storage) {
            if blockNextRead.withLock({ value in defer { value = false }; return value }) {
                readingNames.fulfill()
                return releaseNames.wait(timeout: .now() + 8) == .success
            }
            return true
        }
        let metadata = WalletsMetadataService(preferences: Defaults(storage: gated))
        let preparing = expectation(description: "Removal is preparing under the bridge lock")
        preparing.assertForOverFulfill = false
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(base: store, beforePreparation: { preparing.fulfill() }), metadata: metadata)
        await assertWalletReload(manager)
        await manager.waitForNamesReload()

        blockNextRead.withLock { $0 = true }
        let reload = Task { await metadata.reload() }
        await fulfillment(of: [readingNames], timeout: 3)
        let removal = Task { try await manager.delete(wallet: wallet, access: manager.accessForTesting()) }
        await fulfillment(of: [preparing], timeout: 3)
        await expectEventually {
            guard case .snapshot(let state) = store.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else { return false }
            return state.ethereumAccount == sibling
        }
        try await removal.value
        XCTAssertNil(fixture.keychain.walletData[wallet.id])
        releaseNames.signal()
        await reload.value
    }

    func testWalletDeletionRevokesBeforeSourceRemovalAndPreservesSiblingMetadata() async throws {
        let fixture = try makeRemovalFixture()
        let removals = Mutex([WalletAuthorityRemoval]())
        let manager = fixture.manager { removal in
            removals.withLock { $0.append(removal) }
            fixture.keychain.events.append("cleanup")
            XCTAssertNotNil(fixture.keychain.walletData[fixture.walletID])
        }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
        let sibling = try XCTUnwrap(manager.wallets.first { $0.id == fixture.siblingID })
        let account = try XCTUnwrap(wallet.accounts.first)
        try await fixture.metadata.rename(wallet, to: "Removed wallet") {}
        try await fixture.metadata.rename(wallet, account: account, to: "Removed account") {}
        try await fixture.metadata.rename(sibling, to: "Sibling wallet") {}
        try await fixture.metadata.rename(sibling, account: account, to: "Sibling account") {}
        defer { fixture.clearMetadata() }

        try await manager.delete(wallet: wallet, access: manager.accessForTesting())

        XCTAssertEqual(removals.withLock { $0.count }, 1)
        guard case .wallet(let id)? = removals.withLock({ $0.first }) else { return XCTFail("Expected whole-wallet revocation") }
        XCTAssertEqual(id, fixture.walletID)
        XCTAssertEqual(fixture.keychain.events, ["cleanup", "delete"])
        XCTAssertNil(fixture.keychain.walletData[fixture.walletID])
        XCTAssertNotNil(fixture.keychain.walletData[fixture.siblingID])
        XCTAssertEqual(manager.wallets.map(\.id), [fixture.siblingID])
        await fixture.metadata.reload()
        XCTAssertNil(fixture.metadata.getWalletName(wallet: wallet))
        XCTAssertNil(fixture.metadata.getAccountName(walletId: wallet.id, account: account))
        XCTAssertEqual(fixture.metadata.getWalletName(wallet: sibling), "Sibling wallet")
        XCTAssertEqual(fixture.metadata.getAccountName(walletId: sibling.id, account: account), "Sibling account")
    }

    func testRemovedAccountIsUnavailableAsSoonAsTheStoreLockIsReleased() async throws {
        for operation in RemovalOperation.allCases {
            let fixture = try makeRemovalFixture()
            let store = ExtensionRequestFileStore(rootURL: fixture.directory, directoryBoundary: fixture.directory,
                dependencies: .init(messages: .testingEnglish))
            let released = expectation(description: "Removal released the store lock")
            let resume = DispatchSemaphore(value: 0)
            defer { resume.signal() }
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(base: store, afterTransaction: {
                released.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let removed = wallet.accounts[1]
            XCTAssertTrue(manager.canUsePublicAccount(removed, wallet: wallet))

            let removal = Task { try await operation.apply(manager: manager, wallet: wallet) }
            await fulfillment(of: [released], timeout: 5)
            XCTAssertEqual(manager.currentWallet(id: wallet.id), wallet)
            XCTAssertFalse(manager.canUsePublicAccount(removed, wallet: wallet))
            XCTAssertNil(manager.reviewCatalog())

            resume.signal()
            try await removal.value
            XCTAssertFalse(manager.canUsePublicAccount(removed, wallet: wallet))
            XCTAssertNotNil(manager.reviewCatalog())
        }
    }

    func testOverlappingWritesFencePublicActionsAndPublishLatestInventory() async throws {
        let fixture = try makeRemovalFixture()
        let deleting = expectation(description: "Deletion holds the repository")
        let release = DispatchSemaphore(value: 0)
        let committed = DispatchSemaphore(value: 0)
        let finishEdit = DispatchSemaphore(value: 0)
        defer { release.signal(); finishEdit.signal() }
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(base: WalletSourceMutationStub { removal in
            guard case .wallet = removal else { return }
            deleting.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }, afterTransaction: {
#if os(macOS)
            guard fixture.keychain.events.last == "update" else { return }
            committed.signal()
            XCTAssertEqual(finishEdit.wait(timeout: .now() + 5), .success)
#endif
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let removed = sibling.accounts[1]
        let deletion = Task { try await manager.delete(wallet: wallet, access: manager.accessForTesting()) }
        await fulfillment(of: [deleting], timeout: 5)

        let edit = Task.detached { [repository = manager.repository] in
#if !os(macOS)
            defer { committed.signal() }
#endif
            return try await repository.update(wallet: sibling, removeAccounts: [removed], willMutateSource: {})
        }
        release.signal()
        XCTAssertEqual(committed.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
        XCTAssertFalse(manager.canUsePublicAccount(removed, wallet: sibling))
        XCTAssertNil(manager.reviewCatalog())

        try await deletion.value
        XCTAssertNil(manager.currentWallet(id: wallet.id))
        XCTAssertEqual(manager.currentWallet(id: sibling.id)?.accounts, [sibling.accounts[0]])
        finishEdit.signal()
        let edited = try await edit.value
        XCTAssertEqual(manager.walletsForDisplay, [edited])
        XCTAssertFalse(manager.canUsePublicAccount(removed, wallet: sibling))
        XCTAssertTrue(manager.canUsePublicAccount(edited.accounts[0], wallet: edited))
        XCTAssertNotNil(manager.reviewCatalog())
    }

    func testFailedRefreshBeforeDeletionPublicationKeepsCommittedInventory() async throws {
        try await assertDeletionSurvivesFailedRefresh(supersededRead: false)
    }

    func testFailedRetryAfterSupersededReadKeepsCommittedDeletion() async throws {
        try await assertDeletionSurvivesFailedRefresh(supersededRead: true)
    }

    private func assertDeletionSurvivesFailedRefresh(supersededRead: Bool) async throws {
        let fixture = try makeRemovalFixture()
        let deleted = expectation(description: "Deletion committed before publication")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in }),
            afterTransaction: {
                deleted.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let account = try XCTUnwrap(wallet.accounts.first)
        let deletion = Task { try await manager.delete(wallet: wallet, access: manager.accessForTesting()) }
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertNil(fixture.keychain.walletData[wallet.id])

        let refreshFinished = DispatchSemaphore(value: 0)
        let refresh = Task.detached { [repository = manager.repository] in
            defer { refreshFinished.signal() }
            if supersededRead {
                guard case .loaded = await repository.load().result else {
                    XCTFail("Expected a successful read before the external change")
                    return WalletRepository.LoadResult.failed
                }
                repository.validity.noteExternalChange()
            }
            fixture.keychain.walletReadStatus = errSecIO
            return await repository.load().result
        }
        release.signal()
        XCTAssertEqual(refreshFinished.wait(timeout: .now() + 5), .success)
        let failure = manager.repository.validity.snapshot
        XCTAssertGreaterThan(failure.lastFailureRevision, failure.inventoryRevision)
        try await deletion.value
        guard case .failed = await refresh.value else { return XCTFail("Expected the newer inventory read to fail") }

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertNil(manager.currentWallet(id: wallet.id))
        XCTAssertEqual(manager.walletsForDisplay.map(\.id), [sibling.id])
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertEqual(manager.canUsePublicAccount(try XCTUnwrap(sibling.accounts.first), wallet: sibling), !supersededRead)
        XCTAssertFalse(manager.canEdit(sibling))
        XCTAssertFalse(manager.canExport(sibling))
        XCTAssertNil(manager.reviewCatalog())

        fixture.keychain.walletReadStatus = errSecSuccess
        await assertWalletReload(manager)
        XCTAssertGreaterThan(manager.repository.validity.snapshot.inventoryRevision, failure.lastFailureRevision)
        XCTAssertEqual(manager.wallets.map(\.id), [sibling.id])
        XCTAssertTrue(manager.canEdit(sibling))
    }

    func testRenameWaitsOffMainActorAndRechecksTheRemovedAccount() async throws {
        try await checkQueuedRename(interruption: .accountRemoved)
    }

    func testPendingRenameCannotApplyToAReplacementWithTheSameIDAndAccounts() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Rename revoked wallet authority") }
        await assertWalletReload(manager)
        let original = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let account = try XCTUnwrap(original.accounts.first)
        let access = manager.accessForTesting()
        defer { access.invalidate() }
        try await manager.rename(original, account: nil, to: "Original wallet", access: access)
        try await manager.rename(original, account: account, to: "Original account", access: access)

        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum))
        replacement.replaceAccounts(original.accounts)
        fixture.keychain.walletData[original.id] = try XCTUnwrap(replacement.exportJSON())
        let current = try fixture.persistedWallet()
        XCTAssertEqual(current.accounts, original.accounts)
        XCTAssertFalse(current.hasSameAccountSource(as: original))

        for target in [nil, account] as [WalletAccount?] {
            do {
                try await manager.rename(original, account: target, to: "Stale", access: access)
                XCTFail("A pending rename followed the replaced wallet")
            } catch WalletKeyStoreError.accountNotFound {}
        }
        await assertWalletReload(manager)
        XCTAssertFalse(manager.canRename(original))
        XCTAssertFalse(manager.canRename(original, account: account))
        XCTAssertTrue(manager.canRename(current, account: account))
        XCTAssertEqual(fixture.metadata.getWalletName(wallet: current), "Original wallet")
        XCTAssertEqual(fixture.metadata.getAccountName(walletId: current.id, account: account), "Original account")
        try await manager.rename(current, account: account, to: "Current account", access: access)
        XCTAssertEqual(fixture.metadata.getAccountName(walletId: current.id, account: account), "Current account")
    }

    func testWalletAndAccountRenameSurviveChangesToOtherEnabledAccounts() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Rename revoked wallet authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let target = wallet.accounts[0]
        let added = fixture.ownedAccounts[2]
        let access = manager.accessForTesting()
        defer { access.invalidate() }

        for (index, accounts) in [[target], [target, added], [added, target]].enumerated() {
            let currentData = try fixture.walletData(accounts: accounts)
            fixture.keychain.walletData[wallet.id] = currentData
            await assertWalletReload(manager)
            XCTAssertTrue(manager.canRename(wallet))
            XCTAssertTrue(manager.canRename(wallet, account: target))

            try await manager.rename(wallet, account: nil, to: "Wallet \(index)", access: access)
            try await manager.rename(wallet, account: target, to: "Account \(index)", access: access)

            XCTAssertEqual(fixture.metadata.getWalletName(wallet: wallet), "Wallet \(index)")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: target), "Account \(index)")
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], currentData)
        }
    }

    func testAccountRenameRejectsRemovedOrChangedTargetAfterOtherAccountsChange() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Rename revoked wallet authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let target = wallet.accounts[0]
        let retained = wallet.accounts[1]
        let changed = WalletAccount(address: retained.address, coin: target.coin, derivation: target.derivation,
            derivationPath: target.derivationPath, publicKey: target.publicKey, extendedPublicKey: target.extendedPublicKey)
        let access = manager.accessForTesting()
        defer { access.invalidate() }
        try await manager.rename(wallet, account: target, to: "Original", access: access)

        for accounts in [[retained], [changed, retained]] {
            let currentData = try fixture.walletData(accounts: accounts)
            fixture.keychain.walletData[wallet.id] = currentData
            await assertWalletReload(manager)
            XCTAssertTrue(manager.canRename(wallet))
            XCTAssertFalse(manager.canRename(wallet, account: target))

            do {
                try await manager.rename(wallet, account: target, to: "Rejected", access: access)
                XCTFail("Rename accepted a removed or changed account")
            } catch WalletKeyStoreError.accountNotFound {}

            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: target), "Original")
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], currentData)
        }
    }

    func testRenamePublishesOnlyChangedNames() async throws {
        let fixture = try makeRemovalFixture()
        let wallet = try fixture.persistedWallet()
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let changes = Mutex(0)
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage)) {
            changes.withLock { $0 += 1 }
        }
        for (name, expected) in [("", 0), ("", 0), ("Primary", 1), ("Primary", 1), ("", 2), ("", 2)] {
            try await metadata.rename(wallet, to: name) {}
            XCTAssertEqual(changes.withLock { $0 }, expected)
        }
    }

    func testUnchangedRenameRefreshesRecoveredLabelsLocally() async throws {
        let fixture = try makeRemovalFixture()
        let wallet = try fixture.persistedWallet()
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage)) {
            XCTFail("An unchanged rename broadcast a storage change")
        }
        await metadata.reload()
        try Defaults.writeNames([wallet.id: "Savings"], to: storage)
        XCTAssertNil(metadata.getWalletName(wallet: wallet))

        let refreshed = expectation(forNotification: .walletDisplayNamesChanged, object: nil) { _ in
            metadata.getWalletName(wallet: wallet) == "Savings"
        }
        try await metadata.rename(wallet, to: "Savings") {}
        await fulfillment(of: [refreshed], timeout: 3)
    }

    func testQueuedRenameStopsWhenItsSessionIsRevoked() async throws {
        try await checkQueuedRename(interruption: .sessionRevoked)
    }

    func testQueuedRenameStopsWhenCancelled() async throws {
        try await checkQueuedRename(interruption: .taskCancelled)
    }

    func testQueuedRenameSurvivesAnUnrelatedCorruptWallet() async throws {
        try await checkQueuedRename(interruption: .catalogCorrupt)
    }

    func testQueuedRenameSurvivesUnrelatedCatalogRecovery() async throws {
        try await checkQueuedRename(interruption: .catalogRecovered)
    }

    func testQueuedRenameSurvivesAnUnrelatedExternalStoreChange() async throws {
        try await checkQueuedRename(interruption: .externalChange)
    }

    func testQueuedRenameSurvivesRemovingAnotherAccountInTheSameWallet() async throws {
        try await checkQueuedRename(interruption: .unrelatedAccountRemoved)
    }

    func testLatestRenameReplacesWalletAndAccountNamesWithoutDroppingOtherLabels() async throws {
        let fixture = try makeRemovalFixture()
        let wallet = try fixture.persistedWallet()
        let account = wallet.accounts[0]
        let accountKey = "\(wallet.id)-\(account.coin.rawValue)-\(account.derivationPath)"
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        var expected = [wallet.id: "Savings", accountKey: "Savings", fixture.siblingID: "Sibling"]
        try Defaults.writeNames(expected, to: storage)
        await fixture.metadata.reload()
        let cases: [(WalletAccount?, String, String)] = [(nil, wallet.id, "Daily"), (account, accountKey, "")]
        for (target, key, proposed) in cases {
            expected[key] = "Saved in another window"
            expected[fixture.siblingID] = "Renamed sibling"
            try Defaults.writeNames(expected, to: storage)

            try await fixture.metadata.rename(wallet, account: target, to: proposed) {}
            expected[key] = proposed.isEmpty ? nil : proposed
            XCTAssertEqual(Defaults.readNames(from: storage), expected)
        }
        XCTAssertEqual(fixture.metadata.getWalletName(wallet: wallet), "Daily")
        XCTAssertNil(fixture.metadata.getAccountName(walletId: wallet.id, account: account))
    }

    private enum QueuedRenameInterruption: Equatable {
        case accountRemoved, unrelatedAccountRemoved, sessionRevoked, taskCancelled, catalogCorrupt, catalogRecovered, externalChange
    }

    private func checkQueuedRename(interruption: QueuedRenameInterruption) async throws {
        let fixture = try makeRemovalFixture()
        let wallet = try fixture.persistedWallet()
        let retained = wallet.accounts[0]
        let removed = wallet.accounts[1]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WalletNamesContention.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let lockURL = root.appendingPathComponent("names.lock")
        let holder = AuthorityFileLock(fileURL: lockURL)
        let waiting = expectation(description: "rename is waiting for lock")
        waiting.assertForOverFulfill = false
        var operations = AuthorityFileLock.Operations.live
        let flock = operations.flock
        operations.flock = { descriptor, operation in
            XCTAssertFalse(Thread.isMainThread)
            do { try flock(descriptor, operation) } catch { waiting.fulfill(); throw error }
        }
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        let service = WalletsMetadataService(preferences: Defaults(storage: storage,
            fileLock: AuthorityFileLock(fileURL: lockURL, operations: operations)))
        let manager = fixture.transactionManager(WalletSourceMutationStub(onRevoke: { _ in
            XCTFail("Rename revoked wallet authority")
        }), metadata: service)
        await assertWalletReload(manager)
        await manager.waitForNamesReload()
        let session = manager.accessForTesting()
        defer { session.invalidate() }
        try await manager.rename(wallet, account: retained, to: "Retained", access: session)
        XCTAssertTrue(try holder.tryAcquire())
        defer { holder.release() }
        let rename = Task {
            try await manager.rename(wallet, account: removed, to: "Stale rename", access: session)
        }
        await fulfillment(of: [waiting], timeout: 2)
        switch interruption {
        case .accountRemoved: fixture.keychain.walletData[wallet.id] = try fixture.walletData(accounts: [retained])
        case .unrelatedAccountRemoved: fixture.keychain.walletData[wallet.id] = try fixture.walletData(accounts: [removed])
        case .sessionRevoked: session.invalidate()
        case .taskCancelled: rename.cancel()
        case .catalogCorrupt, .catalogRecovered:
            let sibling = try XCTUnwrap(fixture.keychain.walletData[fixture.siblingID])
            fixture.keychain.walletData[fixture.siblingID] = Data("corrupt".utf8)
            await assertWalletReload(manager, succeeds: false)
            XCTAssertTrue(manager.canExport(wallet))
            if interruption == .catalogRecovered {
                fixture.keychain.walletData[fixture.siblingID] = sibling
                await assertWalletReload(manager)
            }
        case .externalChange: manager.repository.validity.noteExternalChange()
        }
        holder.release()
        let shouldSave = [.unrelatedAccountRemoved, .catalogCorrupt, .catalogRecovered, .externalChange].contains(interruption)
        do {
            try await rename.value
            XCTAssertTrue(shouldSave, "Stale rename was saved")
        } catch WalletCredentialError.authorizationUnavailable where interruption == .sessionRevoked {
        } catch WalletKeyStoreError.accountNotFound where interruption == .accountRemoved {
        } catch is CancellationError where interruption == .taskCancelled {}
        await service.reload()
        XCTAssertEqual(service.getAccountName(walletId: wallet.id, account: removed), shouldSave ? "Stale rename" : nil)
        XCTAssertEqual(service.getAccountName(walletId: wallet.id, account: retained), "Retained")
    }

    func testMalformedLabelsDoNotPreventWalletRemoval() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let wallet = try fixture.persistedWallet()
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let near = "\(wallet.id)-397-m/44'/397'/0'"
        storage.set([wallet.id: "Remove", near: "Old NEAR label", fixture.siblingID: "Keep", "bad": 17] as [String: Any], forKey: "walletsAndAccountsNames")
        try await manager.delete(wallet: wallet, access: manager.accessForTesting())
        XCTAssertNil(fixture.keychain.walletData[wallet.id])
        await fixture.metadata.reload()
        XCTAssertEqual(storage.object(forKey: "walletsAndAccountsNames") as? [String: String], [fixture.siblingID: "Keep"])
    }

    func testFailedWholeWalletRemovalPreservesDisabledNames() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let wallet = try fixture.persistedWallet()
        let disabled = fixture.ownedAccounts[5]
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let original = [wallet.id: "Wallet", "\(wallet.id)-\(disabled.coin.rawValue)-\(disabled.derivationPath)": "Previously enabled"]
        storage.set(original, forKey: "walletsAndAccountsNames")
        fixture.keychain.deleteStatus = errSecInteractionNotAllowed
        do {
            try await manager.delete(wallet: wallet, access: manager.accessForTesting())
            XCTFail("Expected the Keychain deletion to fail")
        } catch is WalletCredentialError {}
        try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [disabled], access: manager.accessForTesting())
        XCTAssertEqual(Defaults.readNames(from: storage), original)
        await fixture.metadata.reload()
        XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: disabled), "Previously enabled")
    }

    func testBothAccountRemovalPathsRejectAReplacementAtTheSamePath() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A stale removal revoked the replacement account") }
        await assertWalletReload(manager)
        let current = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let old = fixture.syntheticAccount(index: 1)
        XCTAssertEqual(old.previewAccountKey, current.accounts[1].previewAccountKey)
        XCTAssertFalse(current.hasAccountMatching(old))
        let staleData = try fixture.walletData(accounts: [current.accounts[0], old])
        let stale = WalletSnapshot(try XCTUnwrap(WalletContainer(validating: current.id, data: staleData)))
        XCTAssertTrue(current.hasSameAccountSource(as: stale))
        let original = fixture.keychain.walletData
        for useEnabledAccounts in [false, true] {
            do {
                if useEnabledAccounts {
                    try await manager.update(wallet: stale, enabledAccounts: [stale.accounts[0]], access: manager.accessForTesting())
                } else {
                    try await manager.update(wallet: stale, removeAccounts: [old], access: manager.accessForTesting())
                }
                XCTFail("A stale removal was accepted")
            } catch WalletKeyStoreError.accountNotFound {}
            XCTAssertEqual(fixture.keychain.walletData, original)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
        }
    }

    func testBothAccountRemovalPathsPreserveConcurrentAdditionsAndSiblingMetadata() async throws {
        for useEnabledAccounts in [false, true] {
            let fixture = try makeRemovalFixture()
            let removedAccounts = Mutex(Set<WalletAccountDescriptor>())
            let manager = fixture.manager { removal in
                guard case .accounts(let accounts) = removal else {
                    return XCTFail("Expected account-scoped revocation")
                }
                removedAccounts.withLock { $0.formUnion(accounts) }
                fixture.keychain.events.append("cleanup")
            }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
            let sibling = try XCTUnwrap(manager.wallets.first { $0.id == fixture.siblingID })
            let retained = wallet.accounts[0]
            let removed = wallet.accounts[1]
            let concurrent = fixture.ownedAccounts[2]
            fixture.keychain.walletData[fixture.walletID] = try fixture.walletData(adding: concurrent)
            let renamed = try fixture.persistedWallet()
            try await fixture.metadata.rename(renamed, to: "Kept wallet") {}
            try await fixture.metadata.rename(renamed, account: retained, to: "Retained") {}
            try await fixture.metadata.rename(renamed, account: removed, to: "Removed") {}
            try await fixture.metadata.rename(renamed, account: concurrent, to: "Concurrent") {}
            try await fixture.metadata.rename(sibling, account: removed, to: "Other wallet") {}
            defer { fixture.clearMetadata() }

            if useEnabledAccounts {
                try await manager.update(wallet: wallet, enabledAccounts: [retained], access: manager.accessForTesting())
            } else {
                try await manager.update(wallet: wallet, removeAccounts: [removed], access: manager.accessForTesting())
            }

            XCTAssertEqual(removedAccounts.withLock { $0 }, [WalletAccountDescriptor(walletID: wallet.id, account: removed)])
            XCTAssertEqual(fixture.keychain.events, ["cleanup", "update"])
            let persisted = try fixture.persistedWallet()
            XCTAssertTrue(persisted.hasSameAccountSource(as: wallet))
            XCTAssertEqual(persisted.accounts, [retained, concurrent])
            let current = try XCTUnwrap(manager.wallets.first { $0.id == wallet.id })
            XCTAssertEqual(current.accounts, persisted.accounts)
            XCTAssertEqual(fixture.metadata.getWalletName(wallet: wallet), "Kept wallet")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: removed), "Removed")
            try await manager.update(wallet: persisted, enabledAccounts: persisted.accounts + [removed], access: manager.accessForTesting())
            XCTAssertEqual(try fixture.persistedWallet().accounts, [retained, concurrent, removed])
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: removed), "Removed")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: retained), "Retained")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: concurrent), "Concurrent")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: sibling.id, account: removed), "Other wallet")
        }
    }

#if os(iOS) || os(visionOS)
    func testAccountEditsRequireReadableSourceBeforeVaultReconciliation() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.passwordData = Data("different".utf8)
        let manager = fixture.manager { _ in XCTFail("An unreadable wallet must not revoke accounts") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        XCTAssertFalse(manager.canEdit(wallet))
        let original = fixture.keychain.walletData
        for useEnabledAccounts in [false, true] {
            do {
                if useEnabledAccounts {
                    try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: manager.accessForTesting())
                } else {
                    try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: manager.accessForTesting())
                }
                XCTFail("An unreadable wallet was modified")
            } catch WalletsManager.Error.unreadableBackup {}
        }
        XCTAssertEqual(fixture.keychain.walletData, original)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testAccountEditRechecksEncryptedMaterialAndCredentialBeforeRevocation() async throws {
        enum Change { case material, passwordBeforeDecryption, passwordBeforeCommit }
        for change in [Change.material, .passwordBeforeDecryption, .passwordBeforeCommit] {
            let fixture = try makeRemovalFixture()
            let originalPassword = try XCTUnwrap(fixture.keychain.passwordData)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub { _ in XCTFail("Stale edit revoked authority") },
                beforeTransaction: {
                    if change == .passwordBeforeCommit { fixture.keychain.passwordData = Data("different".utf8) }
                    if change == .material { fixture.keychain.walletData[fixture.walletID] = Vectors.walletCoreJSONPrivateKeyFixture }
                }
            ))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let credentials = fixture.credentials(for: manager)
            let grant = try XCTUnwrap(credentials.verify(password: String(decoding: originalPassword, as: UTF8.self),
                challenge: credentials.makeWalletAccessChallenge()))
            let session = try XCTUnwrap(credentials.accessSession(authorization: grant))
            if change == .passwordBeforeDecryption {
                fixture.keychain.beforeWalletRead = { [weak fixture] _ in
                    fixture?.keychain.passwordData = Data("different".utf8)
                }
            }
            do {
                try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: session)
                XCTFail("Stale edit committed")
            } catch WalletsManager.Error.accountSourceChanged where change == .material {
            } catch WalletsManager.Error.unreadableBackup where change != .material {}
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.mutationCount, 0)
            XCTAssertEqual(credentials.permitsAuthenticatedPresentation(session), change == .material)
            fixture.keychain.passwordData = originalPassword
            XCTAssertEqual(credentials.validateAccess(session), change == .material)
        }
    }
#endif

    private func editReadCheck(walletID: String, addingAccounts: Bool = false,
                               insideTransaction: @escaping @Sendable () -> Bool) -> @Sendable (String) -> Void {
#if os(iOS) || os(visionOS)
        let remaining = Mutex(addingAccounts ? 2 : 1)
#else
        let remaining = Mutex(addingAccounts ? 1 : 0)
#endif
        return { id in
            if remaining.withLock({ reads in defer { reads -= 1 }; return reads > 0 }) {
                XCTAssertEqual(id, walletID)
                XCTAssertFalse(insideTransaction())
                return
            }
            XCTAssertTrue(insideTransaction(), "Read current accounts under the transaction lock")
        }
    }

    func testAccountAddedAndGrantedAtTransactionEntrySurvivesBothRemovalPaths() async throws {
        for useEnabledAccounts in [false, true] {
            let fixture = try makeRemovalFixture()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-edit-race-\(UUID().uuidString)")
            defer {
                try? FileManager.default.removeItem(at: directory)
                fixture.clearMetadata()
            }
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory,
                dependencies: storeDependenciesForTesting())
            let staleWallet = try fixture.persistedWallet()
            let retained = staleWallet.accounts[0]
            let removed = staleWallet.accounts[1]
            let concurrent = fixture.ownedAccounts[2]
            let removedDescriptor = WalletAccountDescriptor(walletID: staleWallet.id, account: removed)
            let concurrentDescriptor = WalletAccountDescriptor(walletID: staleWallet.id, account: concurrent)
            let removedOrigin = "https://removed-account.example"
            let concurrentOrigin = "https://concurrent-account.example"
            try grant(removedDescriptor, in: store, id: 1, origin: removedOrigin)
            try await fixture.metadata.rename(staleWallet, account: removed, to: "Removed") {}
            let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
            let transactionEntries = Mutex(0)
            let insideTransaction = Mutex(false)
            let grantConcurrent = try preparedGrant(concurrentDescriptor, in: store, id: 2, origin: concurrentOrigin)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: store,
                beforeTransaction: {
                    transactionEntries.withLock { $0 += 1 }
                    fixture.keychain.walletData[fixture.walletID] = try fixture.walletData(adding: concurrent)
                    try grantConcurrent()
                    var names = Defaults.readNames(from: storage)
                    names["\(staleWallet.id)-\(concurrent.coin.rawValue)-\(concurrent.derivationPath)"] = "Concurrent"
                    try Defaults.writeNames(names, to: storage)
                },
                beforePreparation: { insideTransaction.withLock { $0 = true } },
                afterTransaction: { insideTransaction.withLock { $0 = false } }
            ))
            await assertWalletReload(manager)
            fixture.keychain.beforeWalletRead = editReadCheck(walletID: staleWallet.id) { insideTransaction.withLock { $0 } }
            fixture.keychain.beforeWalletWrite = {
                XCTAssertTrue(insideTransaction.withLock { $0 }, "Source accounts must be written before releasing the transaction")
            }

            if useEnabledAccounts {
                try await manager.update(wallet: staleWallet, enabledAccounts: [retained], access: manager.accessForTesting())
            } else {
                try await manager.update(wallet: staleWallet, removeAccounts: [removed], access: manager.accessForTesting())
            }
            fixture.keychain.beforeWalletRead = nil
            fixture.keychain.beforeWalletWrite = nil
            await fixture.metadata.reload()

            XCTAssertEqual(transactionEntries.withLock { $0 }, 1)
            XCTAssertEqual(fixture.keychain.events, ["update"])
            let persisted = try fixture.persistedWallet()
            XCTAssertEqual(Set(persisted.accounts.map(\.previewAccountKey)), [retained.previewAccountKey, concurrent.previewAccountKey])
            XCTAssertEqual(manager.wallets.first { $0.id == staleWallet.id }?.accounts, persisted.accounts)
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: staleWallet.id, account: removed), "Removed")
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: staleWallet.id, account: concurrent), "Concurrent")
            guard case .snapshot(let removedState) = store.configurationSnapshot(configurationKey: removedOrigin, profileIdentifier: nil),
                  case .snapshot(let concurrentState) = store.configurationSnapshot(configurationKey: concurrentOrigin, profileIdentifier: nil) else {
                return XCTFail("Expected current authority snapshots")
            }
            XCTAssertNil(removedState.ethereumAccount)
            XCTAssertEqual(concurrentState.ethereumAccount, concurrentDescriptor)
        }
    }

    func testAccountAdditionsAndWalletImportsUseTheSourceMutationBoundary() async throws {
        let fixture = try makeRemovalFixture()
        let transactionEntries = Mutex(0)
        let revocations = Mutex(0)
        let insideTransaction = Mutex(false)
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in revocations.withLock { $0 += 1 } }),
            beforePreparation: {
                transactionEntries.withLock { $0 += 1 }
                insideTransaction.withLock { $0 = true }
            },
            afterTransaction: { insideTransaction.withLock { $0 = false } }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
        let added = fixture.ownedAccounts[2]
        fixture.keychain.beforeWalletRead = editReadCheck(walletID: wallet.id, addingAccounts: true) { insideTransaction.withLock { $0 } }
        fixture.keychain.beforeWalletWrite = { XCTAssertTrue(insideTransaction.withLock { $0 }) }

        try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [added], access: manager.accessForTesting())

        XCTAssertEqual(transactionEntries.withLock { $0 }, 1)
        XCTAssertEqual(revocations.withLock { $0 }, 0)
        XCTAssertEqual(fixture.keychain.events, ["update"])
        fixture.keychain.beforeWalletRead = nil
        XCTAssertTrue(try fixture.persistedWallet().accounts.contains { $0.previewAccountKey == added.previewAccountKey })
        fixture.keychain.beforeWalletRead = { _ in XCTAssertTrue(insideTransaction.withLock { $0 }) }

        let imported = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: manager.accessForTesting())
        fixture.keychain.beforeWalletRead = nil
        fixture.keychain.beforeWalletWrite = nil

        XCTAssertEqual(transactionEntries.withLock { $0 }, 2)
        XCTAssertEqual(revocations.withLock { $0 }, 0)
        XCTAssertEqual(fixture.keychain.events, ["update", "add"])
        XCTAssertNotNil(fixture.keychain.walletData[imported.id])
    }

    func testAccountLimitRejectsOverflowBeforeWritingOrRevoking() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData[fixture.siblingID] = try fixture.walletData(accountCount: 16_382)
        let manager = fixture.manager { _ in XCTFail("Rejected edits must not revoke authority") }
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets.flatMap(\.accounts).count, 16_384)
        let current = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let originalData = fixture.keychain.walletData
        let originalWallets = manager.wallets
        let replacement = Array(current.accounts.dropFirst()) + [fixture.ownedAccounts[3], fixture.ownedAccounts[4]]

        do {
            try await manager.update(wallet: current, enabledAccounts: replacement, access: manager.accessForTesting())
            XCTFail("Expected the aggregate account limit to reject the edit")
        } catch WalletsManager.Error.invalidInput {
        }

        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.keychain.walletData, originalData)
        XCTAssertEqual(manager.wallets, originalWallets)
        XCTAssertEqual(fixture.mutationCount, 0)
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets, originalWallets)
    }

#if os(iOS) || os(visionOS)
    func testPublicationCapacityRejectsAggregateEnvelopeBeforeMutation() async throws {
        let fixture = try RemovalFixture(walletID: String(repeating: "a", count: 256), siblingID: String(repeating: "b", count: 256))
        addTeardownBlock { await fixture.cleanup() }
        fixture.keychain.walletData[fixture.siblingID] = try fixture.walletData(accountCount: 5_000)
        let manager = fixture.manager { _ in XCTFail("Rejected edits must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let removed = try XCTUnwrap(wallet.accounts.first)
        try await fixture.metadata.rename(wallet, account: removed, to: "Keep this name") {}
        let hdWallet = try XCTUnwrap(WalletHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic, passphrase: ""))
        defer { hdWallet.invalidate() }
        let derived = try XCTUnwrap(hdWallet.ethereumPreviewAccounts(accountRange: 2..<5_001))
        let replacement = Array(wallet.accounts.dropFirst()) + derived.map {
            WalletAccount(address: $0.address, coin: $0.coin, derivation: $0.derivation,
                          derivationPath: $0.derivationPath, publicKey: "", extendedPublicKey: "")
        }
        var proposedData = fixture.keychain.walletData
        proposedData[fixture.walletID] = try fixture.walletData(accounts: replacement)
        var proposed = try fixture.publicationSource(records: proposedData)
        var current = try fixture.publicationSource()
        defer { proposed.resetSecrets(); current.resetSecrets() }
        let size = try SafariApprovalVault.publicationSize(source: proposed)
        XCTAssertTrue(proposed.catalog.isValid)
        XCTAssertTrue(try SafariApprovalVault.publicationSize(source: current).fitsCapacity)
        XCTAssertLessThan(size.sourceBytes, SafariApprovalVault.maximumEnvelopeBytes)
        XCTAssertGreaterThan(size.envelopeBytes, SafariApprovalVault.maximumEnvelopeBytes)
        let originalData = fixture.keychain.walletData
        let originalWallets = manager.wallets
        let invalidationsBeforeEdit = fixture.vaultInvalidationCount

        do {
            try await manager.update(wallet: wallet, enabledAccounts: replacement, access: manager.accessForTesting())
            XCTFail("Expected the aggregate envelope to exceed publication capacity")
        } catch SafariApprovalVault.Error.payloadTooLarge {
        }

        XCTAssertEqual(fixture.keychain.walletData, originalData)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(manager.wallets, originalWallets)
        XCTAssertEqual(fixture.mutationCount, 0)
        XCTAssertEqual(fixture.vaultInvalidationCount, invalidationsBeforeEdit)
        XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: removed), "Keep this name")
    }

    func testPublicationCapacityCountsRawSiblingBytesBeforeCreationAndImport() async throws {
        for createWallet in [false, true] {
            let fixture = try makeRemovalFixture()
            let padding = Data(repeating: 32, count: SafariApprovalVault.maximumEnvelopeBytes)
            fixture.keychain.walletData[fixture.siblingID] = try fixture.walletData() + padding
            let manager = fixture.manager { _ in XCTFail("Rejected insertions must not revoke authority") }
            await assertWalletReload(manager)
            var source = try fixture.publicationSource()
            defer { source.resetSecrets() }
            let size = try SafariApprovalVault.publicationSize(source: source)
            XCTAssertTrue(source.catalog.isValid)
            XCTAssertGreaterThan(size.sourceBytes, SafariApprovalVault.maximumEnvelopeBytes)
            XCTAssertLessThan(size.envelopeBytes, SafariApprovalVault.maximumEnvelopeBytes)
            let originalData = fixture.keychain.walletData
            let originalWallets = manager.wallets

            do {
                if createWallet {
                    _ = try await manager.createWallet(access: manager.accessForTesting())
                } else {
                    _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                                   inputPassword: nil, access: manager.accessForTesting())
                }
                XCTFail("Expected raw sibling bytes to exceed publication capacity")
            } catch SafariApprovalVault.Error.payloadTooLarge {
            }

            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(manager.wallets, originalWallets)
            XCTAssertEqual(fixture.mutationCount, 0)
            XCTAssertEqual(fixture.vaultInvalidationCount, 0)
        }
    }

    func testByteOversizedCatalogAllowsNonexpandingRemovalsButNotAdditions() async throws {
        for useEnabledAccounts in [false, true] {
            let fixture = try makeRemovalFixture()
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.walletData()) as? [String: Any])
            object["name"] = String(repeating: "n", count: SafariApprovalVault.maximumEnvelopeBytes)
            fixture.keychain.walletData[fixture.walletID] = try JSONSerialization.data(withJSONObject: object)
            let manager = fixture.manager { _ in }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            var original = try fixture.publicationSource()
            defer { original.resetSecrets() }
            let originalSize = try SafariApprovalVault.publicationSize(source: original)
            XCTAssertTrue(original.catalog.isValid)
            XCTAssertFalse(originalSize.fitsCapacity)
            let originalData = fixture.keychain.walletData

            do {
                try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]],
                                         access: manager.accessForTesting())
                XCTFail("Oversized publications must not accept additions")
            } catch SafariApprovalVault.Error.payloadTooLarge {
            }
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.vaultInvalidationCount, 0)

            if useEnabledAccounts {
                try await manager.update(wallet: wallet, enabledAccounts: Array(wallet.accounts.dropLast()), access: manager.accessForTesting())
            } else {
                try await manager.update(wallet: wallet, removeAccounts: [try XCTUnwrap(wallet.accounts.last)], access: manager.accessForTesting())
            }
            var reduced = try fixture.publicationSource()
            defer { reduced.resetSecrets() }
            let reducedSize = try SafariApprovalVault.publicationSize(source: reduced)
            XCTAssertFalse(reducedSize.fitsCapacity)
            XCTAssertLessThan(reducedSize.sourceBytes, originalSize.sourceBytes)
            XCTAssertLessThan(reducedSize.envelopeBytes, originalSize.envelopeBytes)
            XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts.count, 1)

            try await manager.delete(wallet: try XCTUnwrap(manager.currentWallet(id: wallet.id)), access: manager.accessForTesting())
            XCTAssertEqual(fixture.keychain.events, ["update", "delete"])
            XCTAssertEqual(fixture.mutationCount, 2)
            XCTAssertEqual(fixture.vaultInvalidationCount, 2)
        }
    }

    func testSafariAccountLimitDoesNotPreventPublishingANativeInventoryChange() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData[fixture.siblingID] = try fixture.walletData(accountCount: 16_384)
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))

        fixture.keychain.walletData[fixture.siblingID] = try fixture.walletData(accountCount: 16_383)
        do {
            _ = try await manager.makeSafariApprovalSourceReader()()
            XCTFail("Safari accepted a catalog with 16,385 accounts")
        } catch {
            let reason = (error as? WalletRepository.InterruptedVaultRead)?.reason ?? error
            guard case WalletsManager.Error.invalidInput = reason else { throw error }
        }

        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertEqual(manager.currentWallet(id: fixture.siblingID)?.accounts.count, 16_383)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertNil(manager.reviewCatalog())
    }
#endif

    func testRemovalFromLargeWalletPreservesAccountOrderAndRevokesOnlyTheRemovedAccount() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData[fixture.walletID] = try fixture.walletData(accountCount: 4_096)
        let wallet = try fixture.persistedWallet()
        var retained = wallet.accounts
        let removed = retained.remove(at: retained.count / 2)
        let revoked = Mutex(Set<WalletAccountDescriptor>())
        let manager = fixture.manager { removal in
            guard case .accounts(let accounts) = removal else { return XCTFail("Expected account-scoped revocation") }
            revoked.withLock { $0.formUnion(accounts) }
        }

        let updated = try await manager.repository.update(wallet: wallet, removeAccounts: [removed],
            willMutateSource: {}, validateAccess: {})

        XCTAssertEqual(updated.accounts, retained)
        XCTAssertEqual(try fixture.persistedWallet().accounts, retained)
        XCTAssertEqual(revoked.withLock { $0 }, [WalletAccountDescriptor(walletID: wallet.id, account: removed)])
    }

    func testOversizedStoredCatalogAllowsExportAndRemovalButNotAdditions() async throws {
        for useEnabledAccounts in [false, true] {
            let fixture = try makeRemovalFixture()
            let siblingData = try fixture.walletData(accountCount: 16_384)
            fixture.keychain.walletData[fixture.siblingID] = siblingData
            let manager = fixture.manager { _ in }
            await assertWalletReload(manager)
            XCTAssertEqual(manager.wallets.flatMap(\.accounts).count, 16_386)
            XCTAssertNil(manager.reviewCatalog())
#if os(iOS) || os(visionOS)
            let token = try manager.repository.validity.token()
            do {
                _ = try await manager.makeSafariApprovalSourceReader()()
                XCTFail("An oversized catalog produced an approval vault source")
            } catch WalletsManager.Error.invalidInput {}
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertNoThrow(try manager.repository.validity.validate(token))
#endif
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let mnemonic = try await exportMnemonicForTesting(manager: manager, wallet: wallet)
            XCTAssertEqual(mnemonic, Vectors.walletCoreJSONMnemonic)
            let originalData = fixture.keychain.walletData

            do {
                try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]],
                                         access: manager.accessForTesting())
                XCTFail("Oversized stores must not accept account additions")
            } catch WalletsManager.Error.invalidInput {
            }
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertTrue(fixture.keychain.events.isEmpty)

            if useEnabledAccounts {
                try await manager.update(wallet: wallet, enabledAccounts: Array(wallet.accounts.dropLast()),
                                         access: manager.accessForTesting())
            } else {
                try await manager.update(wallet: wallet, removeAccounts: [try XCTUnwrap(wallet.accounts.last)],
                                         access: manager.accessForTesting())
            }
            await assertWalletReload(manager)
            XCTAssertEqual(manager.wallets.flatMap(\.accounts).count, 16_385)
            XCTAssertNil(manager.reviewCatalog())

            try await manager.delete(wallet: try XCTUnwrap(manager.currentWallet(id: fixture.walletID)),
                                     access: manager.accessForTesting())
            await assertWalletReload(manager)
            XCTAssertEqual(manager.wallets.flatMap(\.accounts).count, 16_384)
            XCTAssertNotNil(manager.reviewCatalog())
            XCTAssertEqual(fixture.keychain.walletData[fixture.siblingID], siblingData)
            XCTAssertEqual(fixture.keychain.events, ["update", "delete"])
        }
    }

    func testSuccessfulImportPublishesInventoryReadAtTransactionEntry() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Unexpected revocation") }),
            beforePreparation: { fixture.keychain.walletData[fixture.siblingID] = nil }
        ))
        await assertWalletReload(manager)
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let account = try XCTUnwrap(sibling.accounts.first)
        let added = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                                inputPassword: nil, access: manager.accessForTesting())

        XCTAssertEqual(UUID(uuidString: added.id)?.uuidString, added.id)
        let expected = [fixture.walletID, added.id].sorted()
        XCTAssertEqual(manager.wallets.map(\.id), expected)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: sibling))
        let catalog = try XCTUnwrap(manager.reviewCatalog())
        XCTAssertEqual(Set(catalog.orderedAccounts.map(\.walletId)), Set(fixture.keychain.walletData.keys))
        XCTAssertEqual(catalog.suggestedAccounts(coin: .ethereum).first?.walletId, expected.first)
        await assertWalletReload(manager)
        XCTAssertEqual(manager.reviewCatalog()?.orderedAccounts, catalog.orderedAccounts)
    }

    func testWalletCreationKeepsReviewOrderThroughUnrelatedEditAndReload() async throws {
        let fixture = try makeRemovalFixture()
        let attributes = KeychainCopyMatchingStub()
        let tied = Date(timeIntervalSince1970: 20)
        let manager = fixture.transactionManager(WalletSourceMutationStub(onRevoke: { _ in XCTFail("Unexpected revocation") }),
            copyMatching: { query, result in
                guard (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true else {
                    return fixture.keychain.copyMatching(query, result)
                }
                attributes.attributes = fixture.keychain.walletData.keys.map { id in
                    attributes.walletAttributes(id: id, createdAt: id == fixture.siblingID ? nil : tied)
                }
                return attributes.copyMatching(query, result)
            })
        await assertWalletReload(manager)
        let original = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let added = try await manager.createWallet(access: manager.accessForTesting())
        XCTAssertEqual(UUID(uuidString: added.id)?.uuidString, added.id)
        let expected = [added.id, original.id, fixture.siblingID]
        func checkOrder() {
            XCTAssertEqual(manager.wallets.map(\.id), expected)
            XCTAssertEqual(manager.reviewCatalog()?.suggestedAccounts(coin: .ethereum).first?.walletId, added.id)
        }
        checkOrder()
        try await manager.update(wallet: original, enabledAccounts: original.accounts + [fixture.ownedAccounts[2]],
                                 access: manager.accessForTesting())
        checkOrder()
        await assertWalletReload(manager)
        checkOrder()
    }

    func testConfirmedImportSurvivesUnavailableOrMismatchedOrderingMetadata() async throws {
        for unavailable in [true, false] {
            let fixture = try makeRemovalFixture()
            let attributes = KeychainCopyMatchingStub()
            let reads = Mutex(0)
            let manager = fixture.transactionManager(WalletSourceMutationStub(onRevoke: { _ in XCTFail("Unexpected revocation") }),
                copyMatching: { query, result in
                    guard fixture.keychain.events.last == "add" else { return fixture.keychain.copyMatching(query, result) }
                    XCTAssertEqual((query as NSDictionary)[kSecReturnAttributes as String] as? Bool, true)
                    XCTAssertEqual((query as NSDictionary)[kSecReturnData as String] as? Bool, false)
                    reads.withLock { $0 += 1 }
                    if unavailable { return errSecIO }
                    attributes.attributes = [fixture.walletID, fixture.siblingID, fixture.siblingID].map {
                        attributes.walletAttributes(id: $0)
                    }
                    return attributes.copyMatching(query, result)
                })
            await assertWalletReload(manager)
            let existing = manager.wallets.map(\.id)
            let added = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                                    inputPassword: nil, access: manager.accessForTesting())

            XCTAssertEqual(reads.withLock { $0 }, 1)
            XCTAssertEqual(fixture.keychain.events, ["add"])
            XCTAssertNotNil(fixture.keychain.walletData[added.id])
            XCTAssertEqual(manager.wallets.map(\.id), existing + [added.id])
            XCTAssertNotNil(manager.reviewCatalog())
        }
    }

    func testAccountEditsAndDeletionPublishInventoryReadAtTransactionEntry() async throws {
        for operation in RemovalOperation.allCases {
            let fixture = try makeRemovalFixture()
            let newAccount = fixture.ownedAccounts[2]
            let changed = try fixture.walletData(adding: newAccount)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub(onRevoke: { _ in }),
                beforePreparation: { fixture.keychain.walletData[fixture.siblingID] = changed }
            ))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            try await operation.apply(manager: manager, wallet: wallet)

            let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
            XCTAssertTrue(manager.canUsePublicAccount(newAccount, wallet: sibling))
            let catalog = try XCTUnwrap(manager.reviewCatalog())
            XCTAssertTrue(catalog.orderedAccounts.contains(.init(walletId: sibling.id, account: newAccount)))
            XCTAssertEqual(manager.wallets.map(\.id), fixture.keychain.walletData.keys.sorted())
            let published = catalog.orderedAccounts
            await assertWalletReload(manager)
            XCTAssertEqual(manager.reviewCatalog()?.orderedAccounts, published)
        }
    }

#if os(iOS) || os(visionOS)
    func testImportChecksReadabilityOfReplacedAndNewlyDiscoveredWallets() async throws {
        try await assertMutationRefreshesReadability { manager, _ in
            _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                            inputPassword: nil, access: manager.accessForTesting())
        }
    }

    func testAccountEditsAndDeletionCheckReadabilityOfReplacedAndNewlyDiscoveredWallets() async throws {
        for operation in RemovalOperation.allCases {
            try await assertMutationRefreshesReadability { manager, wallet in
                try await operation.apply(manager: manager, wallet: wallet)
            }
        }
    }

    private func assertMutationRefreshesReadability(
        _ mutate: @MainActor (WalletsManager, WalletSnapshot) async throws -> Void
    ) async throws {
        let fixture = try makeRemovalFixture()
        let source = Vectors.ownedMnemonicWalletJSON
        fixture.keychain.walletData[fixture.siblingID] = source
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: source) as? [String: Any])
        var crypto = try XCTUnwrap(record["crypto"] as? [String: Any])
        crypto["mac"] = String(repeating: "00", count: 32)
        record["crypto"] = crypto
        let damaged = try JSONSerialization.data(withJSONObject: record)
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub { _ in },
            beforePreparation: {
                fixture.keychain.walletData[fixture.siblingID] = damaged
                fixture.keychain.walletData["discovered"] = source
            }
        ))
        await assertWalletReload(manager)
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let account = try XCTUnwrap(sibling.accounts.first)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: sibling))
        XCTAssertNil(manager.currentWallet(id: "discovered"))

        try await mutate(manager, XCTUnwrap(manager.currentWallet(id: fixture.walletID)))

        let refreshed = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        XCTAssertEqual(refreshed.accounts, sibling.accounts)
        XCTAssertFalse(refreshed.hasSameAccountSource(as: sibling))
        XCTAssertTrue(manager.needsWalletCheck(sibling))
        XCTAssertTrue(manager.isWalletUnreadable(refreshed))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: refreshed))
        XCTAssertFalse(manager.canExport(refreshed))
        XCTAssertFalse(manager.canEdit(refreshed))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: sibling))
        XCTAssertFalse(manager.canExport(sibling))
        XCTAssertFalse(manager.canEdit(sibling))
        let discovered = try XCTUnwrap(manager.currentWallet(id: "discovered"))
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: discovered))
        XCTAssertTrue(manager.canExport(discovered))
        XCTAssertTrue(manager.canEdit(discovered))
    }
#endif

    func testWalletCreationAndImportCountPersistedAccountsAtTransactionEntry() async throws {
        for createWallet in [true, false] {
            let fixture = try makeRemovalFixture()
            let siblingData = try fixture.walletData(accountCount: 16_382)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Creation must not revoke authority") }),
                beforePreparation: { fixture.keychain.walletData[fixture.siblingID] = siblingData }
            ))
            await assertWalletReload(manager)
            let originalWallets = manager.wallets
            var expectedData = fixture.keychain.walletData
            expectedData[fixture.siblingID] = siblingData

            do {
                if createWallet {
                    _ = try await manager.createWallet(access: manager.accessForTesting())
                } else {
                    _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                                    inputPassword: nil, access: manager.accessForTesting())
                }
                XCTFail("Expected the aggregate account limit to reject the insertion")
            } catch WalletsManager.Error.invalidInput {
            }

            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData, expectedData)
            XCTAssertEqual(manager.wallets, originalWallets)
            XCTAssertEqual(fixture.mutationCount, 0)
            XCTAssertTrue(manager.isStoreReady)
            await assertWalletReload(manager)
            XCTAssertEqual(manager.wallets.flatMap(\.accounts).count, 16_384)
        }
    }

    func testHealthyRefreshDoesNotAbortWalletImport() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Import must not revoke existing accounts") }
        await assertWalletReload(manager)
        let original = fixture.keychain.walletData
        let entered = expectation(description: "Import reached source mutation preparation")
        let refreshed = expectation(description: "Healthy refresh started")
        let release = DispatchSemaphore(value: 0)
        let armed = Mutex(true)
        defer { release.signal(); fixture.keychain.beforeWalletRead = nil }
        fixture.keychain.beforeWalletRead = { id in
            guard original[id] == nil, armed.withLock({ value in defer { value = false }; return value }) else { return }
            entered.fulfill()
            release.wait()
        }
        let access = manager.accessForTesting()
        defer { access.invalidate() }
        let importing = Task {
            try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: access)
        }
        await fulfillment(of: [entered], timeout: 10)
        let refresh = Task { refreshed.fulfill(); return await manager.reloadFromStore() }
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertEqual(manager.loadState, .ready)
        release.signal()
        let wallet = try await importing.value
        let loaded = await refresh.value
        XCTAssertTrue(loaded)
        XCTAssertEqual(fixture.keychain.events, ["add"])
        XCTAssertEqual(fixture.keychain.walletData.count, original.count + 1)
        for (id, bytes) in original { XCTAssertEqual(fixture.keychain.walletData[id], bytes) }
        let exported = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet)
        XCTAssertEqual(WalletCrypto.hexData(string: exported), Vectors.onePrivateKey)
    }

    func testCorruptExistingCatalogAtMutationEntryInvalidatesStoreWithoutWriting() async throws {
        try await assertCorruptCatalogAtMutationEntry(thenUnavailable: false)
    }

    func testUnavailableReloadBeforeMutationFailureReturnsDoesNotMaskCorruption() async throws {
        try await assertCorruptCatalogAtMutationEntry(thenUnavailable: true)
    }

    private func assertCorruptCatalogAtMutationEntry(thenUnavailable: Bool) async throws {
        for deleting in [false, true] {
            let fixture = try makeRemovalFixture()
            let reload = LockedTestValue<(@Sendable () -> Void)?>(nil)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Corrupt catalog must not revoke authority") }),
                beforePreparation: { fixture.keychain.walletData[fixture.siblingID] = Data("corrupt".utf8) },
                afterTransaction: { reload.value?() }
            ))
            await assertWalletReload(manager)
            if thenUnavailable {
                reload.value = { [weak repository = manager.repository] in
                    guard let repository, case .loaded(.corrupt) = repository.validity.snapshot.status else {
                        return XCTFail("The mutation must observe corruption before the failed reload")
                    }
                    fixture.keychain.walletReadStatus = errSecInteractionNotAllowed
                    repository.assumeIsolated { repository in
                        guard case .failed = repository.load().result else { return XCTFail("Expected the later read to fail") }
                    }
                }
            }
#if os(iOS) || os(visionOS)
            let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager)
#endif
            let original = manager.wallets
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let token = try manager.repository.validity.token()
            do {
                if deleting {
                    try await manager.delete(wallet: wallet, access: manager.accessForTesting())
                } else {
                    try await manager.update(wallet: wallet, removeAccounts: [], access: manager.accessForTesting())
                }
                XCTFail("Corrupt catalog accepted a mutation")
            } catch WalletsManager.LoadFailure.corrupt {}
            XCTAssertEqual(manager.loadState, .failed(thenUnavailable ? .unavailable : .corrupt))
            if thenUnavailable {
                let current = manager.repository.validity.snapshot
                XCTAssertGreaterThan(current.lastFailureRevision, try XCTUnwrap(current.lastCorruptionRevision))
                XCTAssertTrue(manager.walletsForDisplay.isEmpty)
            }
            XCTAssertFalse(manager.isStoreReady)
            XCTAssertThrowsError(try manager.repository.validity.validate(token))
            XCTAssertEqual(manager.wallets, original)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
#if os(iOS) || os(visionOS)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
#endif
        }
    }

    func testWalletCreationAndImportDoNotPublishAfterFailedInsertion() async throws {
        for createWallet in [true, false] {
            for status in [errSecDuplicateItem, errSecIO] {
                let fixture = try makeRemovalFixture()
                let manager = fixture.manager { _ in XCTFail("Creation must not revoke authority") }
                await assertWalletReload(manager)
                let originalData = fixture.keychain.walletData
                let originalWallets = manager.wallets
                fixture.keychain.addStatus = status

                do {
                    if createWallet {
                        _ = try await manager.createWallet(access: manager.accessForTesting())
                    } else {
                        _ = try await manager.addWallet(
                            input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                            inputPassword: nil,
                            access: manager.accessForTesting()
                        )
                    }
                    XCTFail("Expected insertion failure")
                } catch WalletCredentialError.failedToSave(let actual) {
                    XCTAssertEqual(actual, status)
                }

                XCTAssertEqual(fixture.keychain.events, ["add"])
                XCTAssertEqual(fixture.keychain.walletData, originalData)
                XCTAssertEqual(manager.wallets, originalWallets)
                XCTAssertEqual(fixture.mutationCount, 0)
            }
        }
    }

    func testFailedImportRetiresOnlyBackupsOfWalletReformattedDuringPreflight() async throws {
        for cancel in [false, true] {
            let fixture = try makeRemovalFixture()
            let original = try XCTUnwrap(fixture.keychain.walletData[fixture.walletID])
            let manager = fixture.transactionManager(InvalidatingWalletSourceMutator {
                fixture.keychain.walletData[fixture.walletID] = original
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            })
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
            let active = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            defer { active.invalidate() }
            let pending = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let unrelated = try await manager.makeExportChallenge(wallet: sibling, kind: .mnemonic)
            defer { pending.invalidate(); unrelated.invalidate() }

            fixture.keychain.walletData[wallet.id] = original + Data([32])
            fixture.keychain.addStatus = errSecIO
            let operation = Task {
                try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                            inputPassword: nil, access: manager.accessForTesting())
            }
            do {
                _ = try await operation.value
                XCTFail("Import unexpectedly succeeded")
            } catch is CancellationError where cancel {
            } catch WalletCredentialError.failedToSave(errSecIO) where !cancel {}

            XCTAssertEqual(fixture.keychain.events, cancel ? [] : ["add"])
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], original)
            XCTAssertEqual(fixture.mutationCount, 0)
            XCTAssertTrue(active.isInvalidated)
            await expectEventually { manager.isStoreReady && manager.reviewCatalog() != nil }
            XCTAssertFalse(pending.isPending(for: manager.authorityID))
            XCTAssertTrue(unrelated.isPending(for: manager.authorityID))
            let fresh = try await exportMnemonicForTesting(manager: manager, wallet: wallet)
            XCTAssertEqual(fresh, Vectors.walletCoreJSONMnemonic)
            XCTAssertTrue(active.isInvalidated)
        }
    }

    func testCanceledImportNeverEntersSourceCommit() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Canceled imports must not revoke authority") }),
            beforeTransaction: { withUnsafeCurrentTask { $0?.cancel() } }
        ))
        await assertWalletReload(manager)
        let originalData = fixture.keychain.walletData
        let originalWallets = manager.wallets
        let operation = Task {
            try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: manager.accessForTesting())
        }

        do {
            _ = try await operation.value
            XCTFail("Canceled preparation must not be committed")
        } catch is CancellationError {
        }

        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.keychain.walletData, originalData)
        XCTAssertEqual(manager.wallets, originalWallets)
    }

    func testFailedJSONDecryptionDoesNotEnterSourceMutation() async throws {
        let fixture = try makeRemovalFixture()
        let transactionEntries = Mutex(0)
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Unexpected revocation") }),
            beforeTransaction: { transactionEntries.withLock { $0 += 1 } }
        ))

        do {
            _ = try await manager.addWallet(
                input: String(decoding: Vectors.walletCoreJSONMnemonicFixture, as: UTF8.self),
                inputPassword: "incorrect password",
                access: manager.accessForTesting()
            )
            XCTFail("Expected decryption to fail")
        } catch WalletKeyStoreError.invalidPassword {
        }

        XCTAssertEqual(transactionEntries.withLock { $0 }, 0)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testOversizedWalletInputRejectsValidationAndImportBeforeSourceMutation() async throws {
        let fixture = try makeRemovalFixture()
        let transactionEntries = Mutex(0)
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Rejected imports must not revoke authority") }),
            beforeTransaction: { transactionEntries.withLock { $0 += 1 } }
        ))
        await assertWalletReload(manager)
        let originalData = fixture.keychain.walletData
        let originalWallets = manager.wallets
        let maximumBytes = WalletImportLimits.maximumInputBytes
        let multiByteInput = String(repeating: "é", count: maximumBytes / 2 + 1)
        XCTAssertLessThan(multiByteInput.count, maximumBytes)
        let inputs = [
            String(repeating: " ", count: maximumBytes) + Vectors.walletCoreJSONMnemonic,
            multiByteInput,
            "{\"padding\":\"" + String(repeating: "a", count: maximumBytes) + "\"}",
        ]

        for input in inputs {
            XCTAssertGreaterThan(input.utf8.count, maximumBytes)
            let validation = await manager.validateWalletInput(input)
            XCTAssertTrue(validation == .inputTooLarge)
            do {
                _ = try await manager.addWallet(input: input, inputPassword: "password", access: manager.accessForTesting())
                XCTFail("Expected oversized input to be rejected")
            } catch WalletImportError.limitExceeded {
            }

            XCTAssertEqual(transactionEntries.withLock { $0 }, 0)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertEqual(manager.wallets, originalWallets)
        }
    }

    func testPBKDF2ImportBudgetRejectionPreservesExistingWalletSources() async throws {
        let fixture = try makeRemovalFixture()
        let transactionEntries = Mutex(0)
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Rejected imports must not revoke authority") }),
            beforeTransaction: { transactionEntries.withLock { $0 += 1 } }
        ))
        await assertWalletReload(manager)
        let originalData = fixture.keychain.walletData
        let originalWallets = manager.wallets
        let source = WalletRepository.Source(
            walletID: fixture.walletID,
            data: try XCTUnwrap(originalData[fixture.walletID]),
            password: try XCTUnwrap(fixture.keychain.passwordData)
        )
        let costs = [
            (rounds: WalletImportLimits.maximumPBKDF2Work + 1, keyLength: 32),
            (rounds: WalletImportLimits.maximumPBKDF2Work / 2 + 1, keyLength: 33),
        ]

        for cost in costs {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Vectors.walletCoreJSONVariantPrivateKeyFixtures[0].json
            ) as? [String: Any])
            var crypto = try XCTUnwrap(json["crypto"] as? [String: Any])
            var parameters = try XCTUnwrap(crypto["kdfparams"] as? [String: Any])
            parameters["c"] = cost.rounds
            parameters["dklen"] = cost.keyLength
            crypto["kdfparams"] = parameters
            json["crypto"] = crypto
            let input = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)

            do {
                _ = try await manager.addWallet(
                    input: input,
                    inputPassword: String(decoding: Vectors.walletCoreJSONPBKDF2PrivateKeyPassword, as: UTF8.self),
                    access: manager.accessForTesting()
                )
                XCTFail("Expected excessive PBKDF2 work to be rejected")
            } catch WalletImportError.limitExceeded {
            }

            XCTAssertEqual(transactionEntries.withLock { $0 }, 0)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertEqual(manager.wallets, originalWallets)
            XCTAssertTrue(try manager.repository.sourceIsCurrent(source.identity))
        }
    }

    func testStoredWalletOverAutomaticVerificationLimitCanBeBackedUpAndReimported() async throws {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.ethereumWeb3PBKDF2Fixture) as? [String: Any])
        var crypto = try XCTUnwrap(record["crypto"] as? [String: Any])
        var parameters = try XCTUnwrap(crypto["kdfparams"] as? [String: Any])
        // Request eight blocks while preserving the fixture's first 32 bytes used for decryption and authentication.
        parameters["dklen"] = 256
        crypto["kdfparams"] = parameters
        record["crypto"] = crypto
        record["address"] = Vectors.walletCoreJSONPrivateKeyAddress
        record["coin"] = WalletCoin.ethereum.rawValue
        let stored = try JSONSerialization.data(withJSONObject: record)
        let fixture = try makeRemovalFixture()
        fixture.keychain.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        fixture.keychain.walletData = [fixture.walletID: stored]
        let manager = fixture.manager { _ in XCTFail("Backup and import must not revoke authority") }
        await assertWalletReload(manager)
        let source = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let account = try XCTUnwrap(source.accounts.first)
        XCTAssertTrue(manager.canExport(source))
#if os(iOS) || os(visionOS)
        XCTAssertTrue(manager.exceedsAutomaticVerificationLimit(source))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: source))
#endif
        let backup = try await exportPrivateKeyForTesting(manager: manager, wallet: source)
        let imported = try await manager.addWallet(input: backup, inputPassword: nil, access: manager.accessForTesting())
        await assertWalletReload(manager)

        let restored = try XCTUnwrap(manager.currentWallet(id: imported.id))
        let restoredAccount = try XCTUnwrap(restored.accounts.first)
        XCTAssertNotEqual(restored.id, source.id)
        XCTAssertEqual(restoredAccount.address, account.address)
        XCTAssertFalse(manager.exceedsAutomaticVerificationLimit(restored))
        XCTAssertTrue(manager.canUsePublicAccount(restoredAccount, wallet: restored))
        XCTAssertEqual(fixture.keychain.walletData[source.id], stored)
        let reexported = try await exportPrivateKeyForTesting(manager: manager, wallet: restored)
        XCTAssertEqual(reexported, backup)
    }

    func testAdmittedMnemonicSolanaAndJSONImportsRoundTripThroughManager() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData = [:]
        let manager = fixture.manager { _ in XCTFail("Import must not revoke authority") }
        let inputs: [(input: String, password: String?, mnemonic: Bool, exported: String)] = [
            (Vectors.walletCoreJSONMnemonic, nil, true, Vectors.walletCoreJSONMnemonic),
            (
                String(decoding: Vectors.walletCoreJSONMnemonicFixture, as: UTF8.self),
                String(decoding: Vectors.walletCoreJSONMnemonicPassword, as: UTF8.self),
                true,
                Vectors.walletCoreJSONMnemonic
            ),
            (Vectors.solanaSequentialSecretKeyBase58, nil, false, Vectors.solanaSequentialSecretKeyBase58),
            (
                String(decoding: Vectors.walletCoreJSONVariantPrivateKeyFixtures[0].json, as: UTF8.self),
                String(decoding: Vectors.walletCoreJSONPBKDF2PrivateKeyPassword, as: UTF8.self),
                false,
                WalletCrypto.hexString(data: Vectors.secpPrivateKey)
            ),
        ]

        for entry in inputs {
            let validation = await manager.validateWalletInput(entry.input)
            XCTAssertTrue(validation == (entry.password == nil ? .valid : .requiresPassword))
            let wallet = try await manager.addWallet(input: entry.input, inputPassword: entry.password, access: manager.accessForTesting())
            let exported = entry.mnemonic
                ? try await exportMnemonicForTesting(manager: manager, wallet: wallet)
                : try await exportPrivateKeyForTesting(manager: manager, wallet: wallet)

            XCTAssertEqual(wallet.isMnemonic, entry.mnemonic)
            XCTAssertEqual(exported, entry.exported)
            XCTAssertNotNil(fixture.keychain.walletData[wallet.id])
        }
        XCTAssertEqual(manager.wallets.count, inputs.count)
    }

    func testExistingWalletDecryptsWithBOMPrefixedStoredPassword() async throws {
        let fixture = try makeRemovalFixture()
        fixture.keychain.walletData[fixture.walletID] = Vectors.ownedMnemonicWalletJSON
        let stored = Data([0xef, 0xbb, 0xbf]) + Vectors.walletCoreJSONMnemonicPassword
        fixture.keychain.passwordData = stored
        let manager = fixture.manager { _ in XCTFail("Export must not revoke authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })

        let mnemonic = try await exportMnemonicForTesting(manager: manager, wallet: wallet)

        XCTAssertEqual(mnemonic, Vectors.walletCoreJSONMnemonic)
        XCTAssertEqual(fixture.keychain.passwordData, stored)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testImportedWalletRoundTripsWithBOMPrefixedStoredPassword() async throws {
        let input = WalletCrypto.hexString(data: Vectors.onePrivateKey)
        for count in 1...2 {
            let fixture = try makeRemovalFixture()
            let stored = Data((String(repeating: "\u{feff}", count: count) + "password").utf8)
            fixture.keychain.passwordData = stored
            fixture.keychain.walletData = [:]
            let manager = fixture.manager { _ in XCTFail("Import must not revoke authority") }

            let wallet = try await manager.addWallet(input: input, inputPassword: nil, access: manager.accessForTesting())
            let exported = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet)

            XCTAssertEqual(exported, input)
            XCTAssertEqual(fixture.keychain.passwordData, stored)
        }
    }

    func testWalletCreationAndImportRejectChangedOrMissingPasswordBeforeCommit() async throws {
        for createWallet in [true, false] {
            for passwordData: Data? in [Data("changed password".utf8), nil] {
                let fixture = try makeRemovalFixture()
                let transactionEntries = Mutex(0)
                let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                    base: WalletSourceMutationStub(onRevoke: { _ in XCTFail("Unexpected revocation") }),
                    beforeTransaction: {
                        transactionEntries.withLock { $0 += 1 }
                        fixture.keychain.passwordData = passwordData
                    }
                ))
                await assertWalletReload(manager)
                let originalData = fixture.keychain.walletData
                let originalWalletIDs = manager.wallets.map(\.id)

                do {
                    if createWallet {
                        _ = try await manager.createWallet(access: manager.accessForTesting())
                    } else {
                        _ = try await manager.addWallet(
                            input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                            inputPassword: nil,
                            access: manager.accessForTesting()
                        )
                    }
                    XCTFail("Expected the stale password to prevent saving")
                } catch WalletsManager.Error.keychainAccessFailure {
                }

                XCTAssertEqual(transactionEntries.withLock { $0 }, 1)
                XCTAssertTrue(fixture.keychain.events.isEmpty)
                XCTAssertEqual(fixture.keychain.walletData, originalData)
                XCTAssertEqual(manager.wallets.map(\.id), originalWalletIDs)
            }
        }
    }

    func testLastAccountDeletionRechecksTheConfirmedAccountBeforeRevokingOrDeleting() async throws {
        for change in ["added", "replaced", "unchanged"] {
            let fixture = try makeRemovalFixture()
            fixture.keychain.walletData[fixture.walletID] = Vectors.ownedMnemonicWalletJSON
            let manager = fixture.manager { _ in XCTAssertEqual(change, "unchanged") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            XCTAssertEqual(wallet.accounts.count, 1)
            let confirmed = try XCTUnwrap(wallet.accounts.first)
            if change == "unchanged" {
                try await manager.delete(wallet: wallet, requiringSoleAccount: confirmed, access: manager.accessForTesting())
                XCTAssertNil(fixture.keychain.walletData[wallet.id])
                continue
            }

            let added = fixture.ownedAccounts[1]
            let accounts = change == "added" ? [confirmed, added] : [added]
            let updated = try fixture.walletData(accounts: accounts)
            fixture.keychain.walletData[wallet.id] = updated
            do {
                try await manager.delete(wallet: wallet, requiringSoleAccount: confirmed, access: manager.accessForTesting())
                XCTFail("A changed last account must require a new confirmation")
            } catch WalletsManager.Error.lastAccountChanged {}
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], updated)
            XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts.map(\.address), accounts.map(\.address))
        }
    }

    func testDuplicateStoredAccountTriggersRecoveryDuringPreviewAdditionAndDeletion() async throws {
        enum Operation: CaseIterable { case preview, page, addition, deletion }
        for operation in Operation.allCases {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("A corrupt wallet revoked an account") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let account = try XCTUnwrap(wallet.accounts.first)
            let access = manager.accessForTesting()
            let preview = try await manager.previewSession(wallet: wallet, access: access)
            defer { preview.invalidate() }
            let corrupt = try fixture.walletData(accounts: wallet.accounts + [account])
            fixture.keychain.walletData[wallet.id] = corrupt
            do {
                switch operation {
                case .preview: _ = try await manager.previewSession(wallet: wallet, access: access)
                case .page: _ = try await preview.previewAccounts(page: 0)
                case .addition:
                    try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
                case .deletion: try await manager.delete(wallet: wallet, access: access)
                }
                XCTFail("Accepted a corrupt account list during \(operation)")
            } catch WalletsManager.Error.accountSourceChanged where operation == .preview || operation == .addition {
            } catch WalletsManager.Error.lastAccountChanged where operation == .deletion {
            } catch is CancellationError where operation == .page {}
            XCTAssertEqual(manager.loadState, .failed(.corrupt))
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), [fixture.siblingID])
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertEqual(preview.status, .invalidated)
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], corrupt)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
        }
    }

    func testMutationPreflightDistinguishesWalletAndCredentialDecodeFailures() async throws {
        enum Operation: CaseIterable { case addAccount, removeAccount, deleteWallet }
        enum Record: CaseIterable { case wallet, password }
        for operation in Operation.allCases {
            for record in Record.allCases {
#if os(macOS)
                if operation == .removeAccount && record == .password { continue }
#endif
                let scenario = "\(operation), \(record)"
                let fixture = try makeRemovalFixture()
                let key = record == .wallet ? "org.lil.wallet.wallet.\(fixture.walletID)" : "org.lil.wallet.password"
                let failing = Mutex(false)
                let manager = fixture.transactionManager(WalletSourceMutationStub { _ in XCTFail("Unexpected revocation") },
                    copyMatching: { [keychain = fixture.keychain] query, result in
                        if failing.withLock({ $0 }), (query as NSDictionary)[kSecAttrAccount as String] as? String == key {
                            return errSecDecode
                        }
                        return keychain.copyMatching(query, result)
                    })
                await assertWalletReload(manager)
                let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
                let account = try XCTUnwrap(wallet.accounts.first)
                let access = manager.accessForTesting()
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
#if os(iOS) || os(visionOS)
                let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                    records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
                let publication = try XCTUnwrap(vault.reviewCatalog())
                let originalKeys = keys.keys
#endif
                failing.withLock { $0 = true }
                do {
                    switch operation {
                    case .addAccount:
                        try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
                    case .removeAccount:
                        try await manager.update(wallet: wallet, removeAccounts: [account], access: access)
                    case .deleteWallet:
                        try await manager.delete(wallet: wallet, access: access)
                    }
                    XCTFail("Committed after failed read: \(scenario)")
                } catch WalletCredentialError.failedToRead(errSecDecode) {}

                XCTAssertTrue(fixture.keychain.events.isEmpty, scenario)
                XCTAssertEqual(fixture.mutationCount, 0, scenario)
                XCTAssertEqual(manager.loadState, record == .wallet ? .failed(.corrupt) : .ready, scenario)
                XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), record == .password, scenario)
#if os(iOS) || os(visionOS)
                await manager.approvalVaultHost.waitForReconciliation()
                if record == .wallet {
                    XCTAssertNil(vault.reviewCatalog(), scenario)
                    XCTAssertTrue(keys.keys.isEmpty, scenario)
                } else {
                    XCTAssertEqual(vault.reviewCatalog()?.identity, publication.identity, scenario)
                    XCTAssertEqual(keys.keys, originalKeys, scenario)
                }
#endif
            }
        }
    }

    func testReadAndDecryptionFailuresDoNotRefreshTheInventoryDuringPreflight() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Failed preparation revoked an account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let revision = manager.repository.validity.snapshot.revision
        let access = manager.accessForTesting()
        for status in [errSecIO, errSecSuccess] {
            fixture.keychain.walletReadStatus = status
            fixture.keychain.passwordData = Data("wrong password".utf8)
            do {
                try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
                XCTFail("An unreadable wallet accepted an account")
            } catch WalletCredentialError.failedToRead(errSecIO) where status == errSecIO {
            } catch WalletsManager.Error.invalidInput where status == errSecSuccess {}
            do {
                try await manager.delete(wallet: wallet, access: access)
                XCTFail("An unreadable wallet was deleted")
            } catch WalletCredentialError.failedToRead(errSecIO) where status == errSecIO {
            } catch WalletKeyStoreError.invalidKey where status == errSecSuccess {}
            XCTAssertEqual(manager.repository.validity.snapshot.revision, revision)
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
        }
    }

    func testConfirmedRemovalRefreshesInventoryAfterAccessExpires() async throws {
        for deleting in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("A stale action revoked an account") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
            let clock = TestClock()
            let access = walletAccessForTesting(authorityID: manager.authorityID, clock: { clock.instant })
            fixture.keychain.walletData[wallet.id] = nil
            fixture.keychain.beforeWalletRead = { id in
                if id == wallet.id { clock.advanceUptime(by: 900_000_000_000) }
            }

            do {
                if deleting {
                    try await manager.delete(wallet: wallet, access: access)
                } else {
                    try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
                }
                XCTFail("A removed wallet was modified")
            } catch WalletsManager.Error.lastAccountChanged where deleting {
            } catch WalletsManager.Error.accountSourceChanged where !deleting {}

            XCTAssertFalse(access.permitsAuthenticatedPresentation(for: manager.authorityID))
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), [sibling.id])
            XCTAssertTrue(manager.canUsePublicAccount(sibling.accounts[0], wallet: sibling))
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.mutationCount, 0)
        }
    }

    func testConfirmedSourceChangeBlocksCachedAddressesWhenRefreshFails() async throws {
        for deleting in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("A stale action revoked an account") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let account = try XCTUnwrap(wallet.accounts.first)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            fixture.keychain.walletData[wallet.id] = nil
            fixture.keychain.beforeWalletRead = { [weak fixture] id in
                if id != wallet.id { fixture?.keychain.walletReadStatus = errSecIO }
            }
            do {
                if deleting {
                    try await manager.delete(wallet: wallet, access: manager.accessForTesting())
                } else {
                    try await manager.update(wallet: wallet, removeAccounts: [account], access: manager.accessForTesting())
                }
                XCTFail("A removed wallet was modified")
            } catch WalletsManager.Error.lastAccountChanged where deleting {
            } catch WalletsManager.Error.accountSourceChanged where !deleting {
            } catch WalletsManager.Error.unreadableBackup where !deleting {}
            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertTrue(fixture.keychain.events.isEmpty)
        }
    }

    func testWholeWalletDeletionRejectsNewOrReplacedAccountsAfterConfirmation() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A changed wallet was revoked") }
        await assertWalletReload(manager)
        let confirmed = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for data in [try fixture.walletData(adding: fixture.ownedAccounts[2]), replacement] {
            fixture.keychain.walletData[confirmed.id] = data
            do {
                try await manager.delete(wallet: confirmed, access: manager.accessForTesting())
                XCTFail("A changed wallet must require a new confirmation")
            } catch WalletsManager.Error.lastAccountChanged {}
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData[confirmed.id], data)
            XCTAssertNotEqual(manager.currentWallet(id: confirmed.id)?.accounts, confirmed.accounts)
            XCTAssertEqual(fixture.mutationCount, 0)
        }
    }

    func testFailedDeletionRetiresBackupsWhenOnlyPreparationSawReformattedBytes() async throws {
        let fixture = try makeRemovalFixture()
        let original = try XCTUnwrap(fixture.keychain.walletData[fixture.walletID])
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub { _ in XCTFail("Stale deletion revoked authority") },
            beforeTransaction: { fixture.keychain.walletData[fixture.walletID] = original }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let active = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
        let pending = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        defer { active.invalidate(); pending.invalidate() }

        fixture.keychain.walletData[wallet.id] = original + Data([32])
        do {
            try await manager.delete(wallet: wallet, access: manager.accessForTesting())
            XCTFail("Stale deletion unexpectedly succeeded")
        } catch WalletsManager.Error.keychainAccessFailure {}

        XCTAssertEqual(fixture.keychain.walletData[wallet.id], original)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.mutationCount, 0)
        XCTAssertTrue(active.isInvalidated)
        XCTAssertFalse(pending.isPending(for: manager.authorityID))
        await expectEventually { manager.isStoreReady && manager.reviewCatalog() != nil }
        let fresh = try await exportMnemonicForTesting(manager: manager, wallet: wallet)
        XCTAssertEqual(fresh, Vectors.walletCoreJSONMnemonic)
    }

    func testDeletionRefreshesAReplacementDiscoveredDuringCommit() async throws {
        let fixture = try makeRemovalFixture()
        let replacement = try fixture.walletData(adding: fixture.ownedAccounts[2])
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub { _ in XCTFail("A changed wallet was revoked") },
            beforePreparation: { fixture.keychain.walletData[fixture.walletID] = replacement }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        do {
            try await manager.delete(wallet: wallet, access: manager.accessForTesting())
            XCTFail("A changed wallet was deleted")
        } catch WalletsManager.Error.lastAccountChanged {}
        XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts, try fixture.persistedWallet().accounts)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testDeletionConflictWithAnOpenPreviewRefreshesInventoryOnce() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.transactionManager(ObservedWalletSourceMutator(
            base: WalletSourceMutationStub { _ in XCTFail("A removed wallet was revoked") },
            beforePreparation: { fixture.keychain.walletData[fixture.walletID] = nil }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: wallet, access: access)
        let revision = manager.repository.validity.snapshot.lastSuccessfulLoadRevision

        do {
            try await manager.delete(wallet: wallet, access: access)
            XCTFail("A removed wallet was deleted again")
        } catch WalletsManager.Error.lastAccountChanged {}

        XCTAssertEqual(preview.status, .invalidated)
        XCTAssertEqual(manager.repository.validity.snapshot.lastSuccessfulLoadRevision, revision + 1)
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertEqual(manager.wallets.map(\.id), [fixture.siblingID])
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testWholeWalletDeletionRejectsAChangedKindWithTheSameAccount() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A different kind of wallet was revoked") }
        await assertWalletReload(manager)
        let confirmed = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.walletData()) as? [String: Any])
        changed.removeValue(forKey: "type")
        fixture.keychain.walletData[confirmed.id] = try JSONSerialization.data(withJSONObject: changed)
        do {
            try await manager.delete(wallet: confirmed, access: manager.accessForTesting())
            XCTFail("A replacement wallet with identical accounts must require a new confirmation")
        } catch WalletsManager.Error.lastAccountChanged {}
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertNotNil(fixture.keychain.walletData[confirmed.id])
    }

    func testWholeWalletDeletionRequiresTheConfirmedMaterialEvenWithoutEnabledAccounts() async throws {
        let other = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        let crypto = try XCTUnwrap(JSONSerialization.jsonObject(with: other) as? [String: Any])["crypto"]
        for empty in [true, false] {
            let fixture = try makeRemovalFixture()
            let data = try fixture.walletData(accounts: empty ? [] : Array(fixture.ownedAccounts.prefix(2)))
            fixture.keychain.walletData[fixture.walletID] = data
            let manager = fixture.manager { _ in XCTFail("Replaced wallet material was revoked") }
            await assertWalletReload(manager)
            let confirmed = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            XCTAssertEqual(confirmed.accounts.isEmpty, empty)
            var replacement = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            replacement["crypto"] = try XCTUnwrap(crypto)
            let updated = try JSONSerialization.data(withJSONObject: replacement)
            fixture.keychain.walletData[confirmed.id] = updated
            let unbound = WalletSnapshot(id: confirmed.id, isMnemonic: confirmed.isMnemonic, accounts: confirmed.accounts)
            for stale in [confirmed, unbound] {
                do {
                    try await manager.delete(wallet: stale, access: manager.accessForTesting())
                    XCTFail("A deletion requires the original encrypted material")
                } catch WalletsManager.Error.lastAccountChanged {}
                XCTAssertEqual(manager.currentWallet(id: confirmed.id)?.accounts, confirmed.accounts)
                XCTAssertEqual(fixture.keychain.walletData[confirmed.id], updated)
                XCTAssertTrue(fixture.keychain.events.isEmpty)
            }
        }
    }

    func testWholeWalletDeletionAllowsMetadataOnlyChanges() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        var updated = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.walletData()) as? [String: Any])
        updated["name"] = "Renamed"
        fixture.keychain.walletData[wallet.id] = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted])
        try await manager.delete(wallet: wallet, access: manager.accessForTesting())
        XCTAssertNil(fixture.keychain.walletData[wallet.id])
    }

    func testSameIDEditRejectsStaleAndUnboundSnapshotsWithIdenticalAccounts() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Editing the replacement revoked authority") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let clone = WalletSnapshot(id: wallet.id, isMnemonic: wallet.isMnemonic, accounts: wallet.accounts)
        let reencrypted = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        let material = try XCTUnwrap(JSONSerialization.jsonObject(with: reencrypted) as? [String: Any])
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.walletData()) as? [String: Any])
        changed["crypto"] = try XCTUnwrap(material["crypto"])
        let replacement = try JSONSerialization.data(withJSONObject: changed)
        fixture.keychain.walletData[wallet.id] = replacement
        await assertWalletReload(manager)
        let current = try XCTUnwrap(manager.currentWallet(id: wallet.id))
        XCTAssertEqual(current.accounts, wallet.accounts)
        XCTAssertFalse(current.hasSameAccountSource(as: wallet))
        XCTAssertTrue(manager.canEdit(current))
        let access = manager.accessForTesting()
        let actions: [(WalletSnapshot) async throws -> Void] = [
            { _ = try await manager.previewSession(wallet: $0, access: access) },
            { try await manager.update(wallet: $0, enabledAccounts: $0.accounts + [fixture.ownedAccounts[2]], access: access) },
            { try await manager.update(wallet: $0, enabledAccounts: [$0.accounts[0]], access: access) },
            { try await manager.update(wallet: $0, removeAccounts: [$0.accounts[1]], access: access) }
        ]
        for (snapshot, unbound) in [(wallet, false), (clone, true)] {
            XCTAssertFalse(manager.canEdit(snapshot))
            for action in actions {
                do {
                    try await action(snapshot)
                    XCTFail("A stale or unbound edit was accepted")
                } catch WalletsManager.Error.accountSourceChanged where !unbound {
                } catch WalletsManager.Error.invalidInput where unbound {}
            }
        }
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.keychain.walletData[wallet.id], replacement)
        XCTAssertEqual(fixture.mutationCount, 0)
    }

    func testFailedAdditionPreparationRetiresOnlyTheReplacedPreview() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A stale account addition revoked an account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: wallet, access: access)
        let other = try await manager.previewSession(wallet: sibling, access: access)
        defer { preview.invalidate(); other.invalidate() }
        let page = try await preview.previewAccounts(page: 0)
        let selected = try XCTUnwrap(page.first { $0.previewAccountKey == fixture.ownedAccounts[2].previewAccountKey })
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        fixture.keychain.walletData[wallet.id] = replacement
        do {
            try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [selected], access: access)
            XCTFail("The old wallet's preview was accepted")
        } catch WalletsManager.Error.accountSourceChanged {}
        XCTAssertEqual(preview.status, .invalidated)
        XCTAssertEqual(other.status, .active)
        XCTAssertEqual(fixture.keychain.walletData[wallet.id], replacement)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
    }

    func testAccountAdditionRefreshesInventoryAfterRemovalBeforeOrDuringCommit() async throws {
        for duringCommit in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub { _ in XCTFail("A missing wallet revoked an account") },
                beforePreparation: { if duringCommit { fixture.keychain.walletData[fixture.walletID] = nil } }
            ))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let access = manager.accessForTesting()
            let preview = try await manager.previewSession(wallet: wallet, access: access)
            if !duringCommit { fixture.keychain.walletData[wallet.id] = nil }
            do {
                try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0], fixture.ownedAccounts[2]], access: access)
                XCTFail("Committed an edit to a removed wallet")
            } catch WalletsManager.Error.accountSourceChanged {}
            XCTAssertEqual(preview.status, .invalidated)
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertEqual(manager.wallets.map(\.id), [fixture.siblingID])
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.mutationCount, 0)
        }
    }

    func testFailedEditRefreshesRemovalConfirmedByPreviewRevalidation() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A failed edit revoked an account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: wallet, access: access)
        fixture.keychain.walletData[wallet.id] = nil
        let first = Mutex(true)
        fixture.keychain.beforeWalletRead = { [weak fixture] _ in
            let fail = first.withLock { value in defer { value = false }; return value }
            fixture?.keychain.walletReadStatus = fail ? errSecIO : errSecSuccess
        }
        do {
            try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
            XCTFail("The first wallet read should fail")
        } catch WalletCredentialError.failedToRead(let status) {
            XCTAssertEqual(status, errSecIO)
        }
        XCTAssertEqual(preview.status, .invalidated)
        XCTAssertEqual(manager.wallets.map(\.id), [fixture.siblingID])
        XCTAssertFalse(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
    }

    func testCancellationDuringFailedPreflightStillRetiresTheUnavailablePreview() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A cancelled edit revoked an account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let access = manager.accessForTesting()
        let preview = try await manager.previewSession(wallet: wallet, access: access)
        defer { preview.invalidate() }
        fixture.keychain.walletReadStatus = errSecIO
        fixture.keychain.beforeWalletRead = { [weak fixture] _ in
            fixture?.keychain.beforeWalletRead = nil
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let edit = Task {
            try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
        }
        do {
            try await edit.value
            XCTFail("The edit ignored cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(edit.isCancelled)
        XCTAssertEqual(preview.status, .unavailable)
        XCTAssertTrue(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.mutationCount, 0)
    }

    func testCancelledEditBlocksCachedAddressAfterConfirmedRemoval() async throws {
        for confirmedByPreview in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("A cancelled edit revoked an account") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let access = manager.accessForTesting()
            let peer = confirmedByPreview ? try await manager.previewSession(wallet: wallet, access: access) : nil
            defer { peer?.invalidate() }
#if os(iOS) || os(visionOS)
            let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager)
#endif
            XCTAssertTrue(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
            fixture.keychain.walletData[wallet.id] = nil
            let first = Mutex(true)
            fixture.keychain.beforeWalletRead = { [weak fixture] id in
                let initial = first.withLock { value in defer { value = false }; return value }
                if initial { withUnsafeCurrentTask { $0?.cancel() } }
                fixture?.keychain.walletReadStatus = id != wallet.id || (initial && confirmedByPreview) ? errSecIO : errSecSuccess
            }
            let edit = Task {
                try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts + [fixture.ownedAccounts[2]], access: access)
            }
            do {
                try await edit.value
                XCTFail("The edit ignored cancellation")
            } catch is CancellationError {}
            if let peer { XCTAssertEqual(peer.status, .invalidated) }
            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertFalse(manager.canUsePublicAccount(wallet.accounts[0], wallet: wallet))
#if os(iOS) || os(visionOS)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
#endif
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.mutationCount, 0)
        }
    }

    func testFailedMutationRetainsObservedInventoryChangesEvenAfterCancellation() async throws {
        enum Change: CaseIterable, Sendable { case removed, replaced }
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for change in Change.allCases {
            for (deleting, cancel) in [(false, false), (false, true), (true, false), (true, true)] {
                let scenario = "\(change), deleting \(deleting), cancel \(cancel)"
                let fixture = try makeRemovalFixture()
                let ids = fixture.keychain.walletData.keys.sorted()
                let changedID = try XCTUnwrap(ids.first)
                let failingID = try XCTUnwrap(ids.last)
                let readChanged = Mutex(false)
                let failed = Mutex(false)
                let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                    base: WalletSourceMutationStub { _ in XCTFail("Failed transaction revoked an account") },
                    beforePreparation: { [keychain = fixture.keychain] in
                        keychain.walletData[changedID] = change == .removed ? nil : replacement
                        keychain.beforeWalletRead = { [weak keychain] id in
                            if id == changedID { readChanged.withLock { $0 = true } }
                            if id == failingID, failed.withLock({ value in defer { value = true }; return !value }) {
                                XCTAssertEqual(readChanged.withLock { $0 }, change == .replaced, scenario)
                                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                            }
                            keychain?.walletReadStatus = id == failingID ? errSecIO : errSecSuccess
                        }
                    }
                ))
                defer { fixture.keychain.beforeWalletRead = nil }
                await assertWalletReload(manager)
                let wallet = try XCTUnwrap(manager.currentWallet(id: changedID))
                let sibling = try XCTUnwrap(manager.currentWallet(id: failingID))
                let account = try XCTUnwrap(wallet.accounts.first)
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
#if os(iOS) || os(visionOS)
                let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                    records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
#endif
                let mutation = Task {
                    let access = manager.accessForTesting()
                    if deleting {
                        try await manager.delete(wallet: sibling, access: access)
                    } else {
                        _ = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey),
                                                        inputPassword: nil, access: access)
                    }
                }
                do {
                    try await mutation.value
                    XCTFail("Transaction committed after an incomplete inventory read (\(scenario))")
                } catch WalletCredentialError.failedToRead(errSecIO) {
                } catch is CancellationError where cancel {}

                XCTAssertTrue(failed.withLock { $0 }, scenario)
                XCTAssertEqual(mutation.isCancelled, cancel, scenario)
                XCTAssertEqual(manager.loadState, .failed(.unavailable), scenario)
                let cached = try XCTUnwrap(manager.currentWallet(id: changedID))
                XCTAssertTrue(cached.hasSameAccountSource(as: wallet), scenario)
                XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet), scenario)
                XCTAssertTrue(fixture.keychain.events.isEmpty, scenario)
                XCTAssertEqual(fixture.mutationCount, 0, scenario)
#if os(iOS) || os(visionOS)
                XCTAssertNil(vault.reviewCatalog(), scenario)
                XCTAssertTrue(keys.keys.isEmpty, scenario)
#endif
            }
        }
    }

    func testFailedInventoryKeepsChangesObservedBeforeASiblingReadFails() async throws {
        enum Change: CaseIterable, Sendable { case unchanged, removed, replaced }
        enum Preview: CaseIterable, Sendable { case absent, alreadyClosed, closeDuringFirstRead, closeDuringSiblingRead, open }
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for change in Change.allCases {
            for lifetime in Preview.allCases where change != .removed || lifetime != .closeDuringFirstRead {
                let scenario = "\(change), \(lifetime)"
                let fixture = try makeRemovalFixture()
                let manager = fixture.manager { _ in XCTFail("Unexpected mutation") }
                await assertWalletReload(manager)
                let wallet = try XCTUnwrap(manager.wallets.first)
                let sibling = try XCTUnwrap(manager.wallets.last)
                XCTAssertNotEqual(wallet.id, sibling.id)
                let account = try XCTUnwrap(wallet.accounts.first)
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
#if os(iOS) || os(visionOS)
                let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                    records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
                let original = try XCTUnwrap(vault.reviewCatalog())
                let originalKeys = keys.keys
#endif
                let preview: WalletPreviewSession? = lifetime == .absent ? nil
                    : try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
                if lifetime == .alreadyClosed { preview?.invalidate() }
                switch change {
                case .unchanged: break
                case .removed: fixture.keychain.walletData[wallet.id] = nil
                case .replaced:
                    let newWallet = try XCTUnwrap(WalletContainer(validating: wallet.id, data: replacement))
                    XCTAssertFalse(wallet.hasSameAccountSource(as: WalletSnapshot(newWallet)))
                    fixture.keychain.walletData[wallet.id] = replacement
                }

                let firstRead = Mutex(false)
                let siblingFailed = Mutex(false)
                defer { fixture.keychain.beforeWalletRead = nil; preview?.invalidate() }
                fixture.keychain.beforeWalletRead = { [weak fixture] id in
                    if id == wallet.id {
                        if lifetime == .closeDuringFirstRead { preview?.invalidate() }
                        firstRead.withLock { $0 = true }
                        fixture?.keychain.walletReadStatus = errSecSuccess
                    } else {
                        if !siblingFailed.withLock({ $0 }) {
                            XCTAssertEqual(firstRead.withLock { $0 }, change != .removed, scenario)
                        }
                        if lifetime == .closeDuringSiblingRead { preview?.invalidate() }
                        siblingFailed.withLock { $0 = true }
                        fixture?.keychain.walletReadStatus = errSecIO
                    }
                }

                await assertWalletReload(manager, succeeds: false)

                XCTAssertTrue(siblingFailed.withLock { $0 }, scenario)
                XCTAssertEqual(manager.loadState, .failed(.unavailable), scenario)
                let cached = try XCTUnwrap(manager.currentWallet(id: wallet.id))
                XCTAssertTrue(cached.hasSameAccountSource(as: wallet), scenario)
                XCTAssertEqual(cached.accounts, wallet.accounts, scenario)
                XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), change == .unchanged, scenario)
                if let preview {
                    XCTAssertEqual(preview.status, lifetime == .open && change == .unchanged ? .active : .invalidated, scenario)
                }
#if os(iOS) || os(visionOS)
                if change == .unchanged {
                    XCTAssertEqual(vault.reviewCatalog()?.identity, original.identity, scenario)
                    XCTAssertEqual(keys.keys, originalKeys, scenario)
                } else {
                    XCTAssertNil(vault.reviewCatalog(), scenario)
                    XCTAssertTrue(keys.keys.isEmpty, scenario)
                }
#endif
            }
        }
    }

    func testClosingPreviewDuringReadCannotHideRemovalFromReloadOrEdit() async throws {
        enum Operation: CaseIterable, Sendable { case reload, failedReload, failedEdit }
        for operation in Operation.allCases {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Unexpected mutation") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
            let account = try XCTUnwrap(wallet.accounts.first)
#if os(iOS) || os(visionOS)
            let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
#endif
            let access = manager.accessForTesting()
            let preview = try await manager.previewSession(wallet: wallet, access: access)
            let entered = expectation(description: "Inventory or preview check started during \(operation)")
            let release = DispatchSemaphore(value: 0)
            let armed = Mutex(true)
            defer { release.signal(); fixture.keychain.beforeWalletRead = nil; preview.invalidate() }
            fixture.keychain.walletData[wallet.id] = nil
            let heldID = operation == .reload ? sibling.id : wallet.id
            fixture.keychain.beforeWalletRead = { [weak fixture] id in
                if id == heldID, armed.withLock({ value in defer { value = false }; return value }) {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
                fixture?.keychain.walletReadStatus = operation == .reload || id == wallet.id ? errSecSuccess : errSecIO
            }
            let task = Task {
                if operation == .failedEdit {
                    do {
                        try await manager.update(wallet: sibling, enabledAccounts: sibling.accounts + [fixture.ownedAccounts[2]], access: access)
                        XCTFail("The failed read accepted an edit")
                    } catch WalletCredentialError.failedToRead(errSecIO) {}
                } else {
                    await assertWalletReload(manager, succeeds: operation == .reload)
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            preview.invalidate()
            release.signal()
            try await task.value

            XCTAssertEqual(preview.status, .invalidated)
            XCTAssertEqual(manager.loadState, operation == .reload ? .ready : .failed(.unavailable))
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertTrue(fixture.keychain.events.isEmpty)
#if os(iOS) || os(visionOS)
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
#endif
        }
    }

#if os(iOS) || os(visionOS)
    func testFailedVaultComparisonDoesNotRestartTheReloadThatRequestedIt() async throws {
        final class IntegrityKey: SafariApprovalIntegrityKeyStoring {
            func loadOrCreate() throws -> SecretBytes { SecretBytes(copying: Data(repeating: 0xa5, count: 32)) }
        }
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Unexpected mutation") }
        let keys = MemoryApprovalKeyStore()
        let vault = SafariApprovalVault(fileURL: fixture.directory.appendingPathComponent("vault"), keyStore: keys)
        let metadata = MetadataPreferenceStorage()
        let host = SafariApprovalVaultHost(vault: vault, defaults: metadata, integrityKeyStore: IntegrityKey(),
            notificationCenter: NotificationCenter(), sourceSnapshot: manager.makeSafariApprovalSourceReader())
        manager.approvalVaultHost = host
        await assertWalletReload(manager)
        await host.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: Notification.Name("unlocked"))
        await host.waitForReconciliation()
        XCTAssertFalse(metadata.dictionaryRepresentation().isEmpty)
        XCTAssertFalse(keys.keys.isEmpty)
        XCTAssertNotNil(vault.reviewCatalog())

        fixture.keychain.walletData[fixture.walletID] = nil
        let reads = LockedTestValue(0)
        defer { fixture.keychain.beforeWalletRead = nil }
        fixture.keychain.beforeWalletRead = { [weak fixture] _ in
            fixture?.keychain.walletReadStatus = reads.increment() <= 6 ? errSecInteractionNotAllowed : errSecSuccess
        }
        await assertWalletReload(manager, succeeds: false)
        await host.waitForReconciliation()

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertLessThanOrEqual(reads.value, 2, "Only the reload and its verification should read the locked sibling")
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testReloadRetiresRemovedOrReplacedWalletWithoutAnyPreview() async throws {
        for replace in [false, true] {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Unexpected mutation") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
            let account = try XCTUnwrap(wallet.accounts.first)
            let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
                records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
            let publication = try XCTUnwrap(vault.reviewCatalog())
            let originalKeys = keys.keys
            await assertWalletReload(manager)
            XCTAssertEqual(vault.reviewCatalog()?.identity, publication.identity)
            XCTAssertEqual(keys.keys, originalKeys)

            if replace {
                fixture.keychain.walletData[wallet.id] = try XCTUnwrap(WalletStoredKey.importHDWallet(
                    mnemonic: Vectors.abandonMnemonic, name: "", password: Vectors.walletCoreJSONMnemonicPassword,
                    coin: .ethereum)?.exportJSON())
            } else {
                fixture.keychain.walletData[wallet.id] = nil
            }
            await assertWalletReload(manager)
            await manager.approvalVaultHost.waitForReconciliation()

            XCTAssertEqual(manager.walletsForDisplay.map(\.id), fixture.keychain.walletData.keys.sorted())
            let catalog = try XCTUnwrap(manager.reviewCatalog())
            XCTAssertFalse(catalog.knownAccounts.contains(WalletAccountDescriptor(walletID: wallet.id, account: account)))
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(sibling.accounts.first), wallet: sibling))
            if replace {
                let replacement = try XCTUnwrap(manager.currentWallet(id: wallet.id))
                XCTAssertFalse(replacement.hasSameAccountSource(as: wallet))
                XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(replacement.accounts.first), wallet: replacement))
            }
            XCTAssertNil(vault.reviewCatalog())
            XCTAssertTrue(keys.keys.isEmpty)
        }
    }

    func testForegroundReloadRetiresRemovedWalletWhilePreviewIsOpening() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Unexpected mutation") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
            records: [wallet.id: try XCTUnwrap(fixture.keychain.walletData[wallet.id])])
        let access = manager.accessForTesting()
        let readingSibling = expectation(description: "Reload enumerated the remaining wallet")
        let opening = expectation(description: "Preview started with the old selection")
        let readingPreview = expectation(description: "Preview read the removed wallet")
        let releaseReload = DispatchSemaphore(value: 0)
        let releasePreview = DispatchSemaphore(value: 0)
        let holdReload = Mutex(true)
        let holdPreview = Mutex(true)
        defer { releaseReload.signal(); releasePreview.signal(); fixture.keychain.beforeWalletRead = nil }
        fixture.keychain.walletData[wallet.id] = nil
        fixture.keychain.beforeWalletRead = { id in
            if id == sibling.id, holdReload.withLock({ value in defer { value = false }; return value }) {
                readingSibling.fulfill()
                XCTAssertEqual(releaseReload.wait(timeout: .now() + 10), .success)
            }
            if id == wallet.id, holdPreview.withLock({ value in defer { value = false }; return value }) {
                readingPreview.fulfill()
                XCTAssertEqual(releasePreview.wait(timeout: .now() + 10), .success)
            }
        }

        let reload = Task { await manager.reloadForForeground() }
        await fulfillment(of: [readingSibling], timeout: 5)
        let preview = Task {
            let selected = try XCTUnwrap(manager.currentWallet(id: wallet.id))
            opening.fulfill()
            return try await manager.previewSession(wallet: selected, access: access)
        }
        await fulfillment(of: [opening], timeout: 5)
        releaseReload.signal()
        await fulfillment(of: [readingPreview], timeout: 5)
        await reload.value
        XCTAssertEqual(manager.walletsForDisplay.map(\.id), [sibling.id])
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(sibling.accounts.first), wallet: sibling))
        releasePreview.signal()
        do {
            let unexpected = try await preview.value
            unexpected.invalidate()
            XCTFail("The removed wallet returned a preview")
        } catch WalletsManager.Error.accountSourceChanged {}
        await manager.approvalVaultHost.waitForReconciliation()

        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testFailedEditRetiresTheRemovedSiblingIdentifiedByAnotherPreview() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("A failed edit revoked an account") }
        await assertWalletReload(manager)
        let edited = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        let (vault, keys) = try fixture.publishVaultWithoutBackgroundWork(for: manager,
            records: [sibling.id: try XCTUnwrap(fixture.keychain.walletData[sibling.id])])
        let access = manager.accessForTesting()
        let unavailable = try await manager.previewSession(wallet: edited, access: access)
        let removed = try await manager.previewSession(wallet: sibling, access: access)
        defer { unavailable.invalidate(); removed.invalidate() }
        fixture.keychain.walletData[sibling.id] = nil
        fixture.keychain.beforeWalletRead = { [weak fixture] id in
            fixture?.keychain.walletReadStatus = id == edited.id ? errSecIO : errSecSuccess
        }

        do {
            try await manager.update(wallet: edited, enabledAccounts: edited.accounts + [fixture.ownedAccounts[2]], access: access)
            XCTFail("A failed wallet read accepted an edit")
        } catch WalletCredentialError.failedToRead(errSecIO) {}

        XCTAssertEqual(unavailable.status, .unavailable)
        XCTAssertEqual(removed.status, .invalidated)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertNil(vault.reviewCatalog())
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.mutationCount, 0)
    }
#endif

    func testAccountAdditionsVerifyNewAddressesBeforeRemovingExistingAccounts() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("An invalid addition revoked an existing account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let original = fixture.keychain.walletData
        let preview = try XCTUnwrap(WalletHDWallet(mnemonic: Vectors.abandonMnemonic, passphrase: ""))
        defer { preview.invalidate() }
        let otherEthereum = try XCTUnwrap(preview.ethereumPreviewAccounts(accountRange: 2..<3)?.first)
        let otherSolana = try XCTUnwrap(preview.solanaPreviewAccounts(accountRange: 0..<1)?.first)
        for unowned in [otherEthereum, otherSolana] {
            do {
                try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0], fixture.ownedAccounts[3], unowned],
                                         access: manager.accessForTesting())
                XCTFail("An account derived from another mnemonic was accepted")
            } catch WalletsManager.Error.invalidInput {}
        }
        XCTAssertEqual(fixture.keychain.walletData, original)
        XCTAssertTrue(fixture.keychain.events.isEmpty)
        XCTAssertEqual(fixture.mutationCount, 0)
#if os(iOS) || os(visionOS)
        XCTAssertEqual(fixture.vaultInvalidationCount, 0)
#endif
    }

    func testPreparedAdditionsRequireTheSameMaterialCredentialAndAccountsButMergeConcurrentEdits() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("An addition revoked an existing account") }
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let original = try XCTUnwrap(fixture.keychain.walletData[wallet.id])
        let credential = try XCTUnwrap(fixture.keychain.passwordData)
        let proposed = wallet.accounts + [fixture.ownedAccounts[2]]
        let prepared = try await manager.repository.prepareAccountAdditions(wallet: wallet, enabledAccounts: proposed)
        XCTAssertNotNil(prepared)
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic, name: "",
            password: credential, coin: .ethereum)?.exportJSON())
        for (data, password, enabled) in [(original, credential, wallet.accounts + [fixture.syntheticAccount(index: 2)]),
                                           (replacement, credential, proposed),
                                           (original, Data("changed".utf8), proposed)] {
            fixture.keychain.walletData[wallet.id] = data
            fixture.keychain.passwordData = password
            do {
                _ = try await manager.repository.update(wallet: wallet, enabledAccounts: enabled, additions: prepared,
                    willMutateSource: { XCTFail("A stale addition reached commit") }, validateAccess: {})
                XCTFail("A stale addition was accepted")
            } catch WalletsManager.Error.accountSourceChanged where data == replacement {
            } catch WalletsManager.Error.keychainAccessFailure where data == original {}
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], data)
        }
        fixture.keychain.passwordData = credential
        let concurrent = fixture.ownedAccounts[3]
        fixture.keychain.walletData[wallet.id] = try fixture.walletData(adding: concurrent)
        let updated = try await manager.repository.update(wallet: wallet, enabledAccounts: proposed, additions: prepared,
            willMutateSource: {}, validateAccess: {})
        XCTAssertEqual(updated.accounts, wallet.accounts + [concurrent, fixture.ownedAccounts[2]])
        XCTAssertEqual(fixture.keychain.events, ["update"])
    }

    func testConcurrentAdditionRequiresMatchingAddressBeforeRemovingAnyAccount() async throws {
        for matches in [false, true] {
            let fixture = try makeRemovalFixture()
            let requested = fixture.ownedAccounts[2]
            let concurrent = matches ? WalletAccount(address: requested.address.cleanHex.uppercased(), coin: .ethereum,
                derivation: .custom, derivationPath: requested.derivationPath, publicKey: "", extendedPublicKey: "")
                : fixture.syntheticAccount(index: 2)
            let other = fixture.ownedAccounts[3]
            let current = Array(fixture.ownedAccounts.prefix(2)) + [other, concurrent]
            let data = try fixture.walletData(accounts: current)
            let manager = fixture.transactionManager(ObservedWalletSourceMutator(
                base: WalletSourceMutationStub { _ in fixture.keychain.events.append("cleanup") },
                beforePreparation: { fixture.keychain.walletData[fixture.walletID] = data }
            ))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
            do {
                try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0], requested], access: manager.accessForTesting())
                XCTAssertTrue(matches)
                XCTAssertEqual(fixture.keychain.events, ["cleanup", "update"])
                XCTAssertEqual(try fixture.persistedWallet().accounts, [wallet.accounts[0], other, concurrent])
            } catch WalletsManager.Error.accountSourceChanged where !matches {
                XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts, current)
                XCTAssertEqual(fixture.keychain.walletData[wallet.id], data)
                XCTAssertTrue(fixture.keychain.events.isEmpty)
                XCTAssertEqual(fixture.mutationCount, 0)
            }
        }
    }

    func testAccountRepairRequiresOwnedAddressesAndCurrentSource() async throws {
        let fixture = try makeRemovalFixture()
        let manager = fixture.manager { _ in XCTFail("Unexpected revocation") }
        await assertWalletReload(manager)
        let stale = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: Vectors.ownedMnemonicWalletJSON))
        let owned = try XCTUnwrap(key.account(index: 0))
        key.removeAccountForCoinDerivationPath(coin: owned.coin, derivationPath: owned.derivationPath)
        let emptyData = try XCTUnwrap(key.exportJSON())
        fixture.keychain.walletData[stale.id] = emptyData
        await assertWalletReload(manager)
        let empty = try XCTUnwrap(manager.currentWallet(id: stale.id))
        XCTAssertTrue(empty.accounts.isEmpty)
        let unowned = fixture.syntheticAccount(index: 2)
        for (wallet, accounts) in [(empty, [owned, unowned]), (stale, stale.accounts + [unowned])] {
            do {
                try await manager.update(wallet: wallet, enabledAccounts: accounts, access: manager.accessForTesting())
                XCTFail("Saved an unverified repair")
            } catch WalletsManager.Error.invalidInput {}
            XCTAssertEqual(fixture.keychain.walletData[wallet.id], emptyData)
        }

        let repair = try await manager.repository.prepareAccountAdditions(wallet: empty, enabledAccounts: [owned])
        XCTAssertNotNil(repair)
        let password = try XCTUnwrap(fixture.keychain.passwordData)
        for (data, credential, proposed) in [(emptyData, password, [unowned]),
                                             (emptyData + Data([32]), password, [owned]),
                                             (emptyData, Data("replaced".utf8), [owned])] {
            fixture.keychain.walletData[empty.id] = data
            fixture.keychain.passwordData = credential
            do {
                _ = try await manager.repository.update(wallet: empty, enabledAccounts: proposed, additions: repair,
                    willMutateSource: { XCTFail("A stale repair reached commit") }, validateAccess: {})
                XCTFail("Saved a stale repair")
            } catch WalletsManager.Error.keychainAccessFailure {}
            XCTAssertEqual(fixture.keychain.walletData[empty.id], data)
        }
    }

    func testPreparedDeletionRejectsChangedWalletOrCredentialBeforeMutation() async throws {
        enum Change: CaseIterable { case wallet, credential, missingWallet }
        for change in Change.allCases {
            let fixture = try makeRemovalFixture()
            let manager = fixture.manager { _ in XCTFail("Stale deletion must not revoke authority") }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
            let prepared = try await manager.repository.prepareDeletion(wallet: wallet)
            XCTAssertEqual(prepared.wallet, wallet)
            switch change {
            case .wallet:
                fixture.keychain.walletData[wallet.id] = try XCTUnwrap(fixture.keychain.walletData[wallet.id]) + Data([32])
            case .credential:
                fixture.keychain.passwordData = Data("replacement".utf8)
            case .missingWallet:
                fixture.keychain.walletData[wallet.id] = nil
            }
            let retained = fixture.keychain.walletData

            do {
                _ = try await manager.repository.delete(prepared, willMutateSource: {
                    XCTFail("SECURITY-MUTATION[source.bytes]: Stale deletion must fail before mutation")
                    throw WalletsManager.Error.keychainAccessFailure
                })
                XCTFail("SECURITY-MUTATION[source.bytes]: Stale deletion was committed")
            } catch WalletsManager.Error.lastAccountChanged where change == .missingWallet {
            } catch WalletsManager.Error.keychainAccessFailure where change != .missingWallet {}

            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData, retained)
        }
    }

    func testCleanupFailureLeavesSourceAndMetadataUnchanged() async throws {
        for operation in RemovalOperation.allCases {
            let fixture = try makeRemovalFixture()
            let cleanupAttempts = Mutex(0)
            let manager = fixture.manager { _ in
                cleanupAttempts.withLock { $0 += 1 }
                throw TestError.cleanupFailed
            }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
            let originalData = fixture.keychain.walletData
            let originalAccounts = wallet.accounts
            let account = wallet.accounts[1]
            try await fixture.metadata.rename(wallet, account: account, to: "Still present") {}
            defer { fixture.clearMetadata() }

            do {
                try await operation.apply(manager: manager, wallet: wallet)
                XCTFail("Cleanup failure must prevent the source mutation")
            } catch TestError.cleanupFailed {
            }

            XCTAssertEqual(cleanupAttempts.withLock { $0 }, 1)
            XCTAssertTrue(fixture.keychain.events.isEmpty)
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertEqual(manager.wallets.first { $0.id == wallet.id }?.accounts, originalAccounts)
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: account), "Still present")
        }
    }

    func testExplicitMetadataRefreshRecoversNamesAfterFailedDeletion() async throws {
        let fixture = try makeRemovalFixture()
        let available = Mutex(false)
        let readingNames = expectation(description: "Initial names read")
        let observedRead = Mutex(false)
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: fixture.metadataSuite))
        let owner = Defaults(storage: storage, migration: .owner {
            if observedRead.withLock({ value in defer { value = true }; return !value }) { readingNames.fulfill() }
            return available.withLock { $0 } ? ["walletsAndAccountsNames": [fixture.siblingID: "Savings"]] : nil
        })
        let metadata = WalletsMetadataService(preferences: owner) {
            XCTFail("Failed deletion broadcast a name change")
        }
        let writer = ObservedWalletSourceMutator(base: WalletSourceMutationStub { _ in },
            beforeTransaction: { available.withLock { $0 = true } })
        let manager = fixture.transactionManager(writer, metadata: metadata)
        await assertWalletReload(manager)
        await fulfillment(of: [readingNames], timeout: 3)
        await manager.waitForNamesReload()
        let wallet = try XCTUnwrap(manager.currentWallet(id: fixture.walletID))
        let sibling = try XCTUnwrap(manager.currentWallet(id: fixture.siblingID))
        XCTAssertNil(metadata.getWalletName(wallet: sibling))
        XCTAssertFalse(metadata.namesReadPending)

        let refreshed = expectation(forNotification: .walletDisplayNamesChanged, object: nil) { _ in
            metadata.getWalletName(wallet: sibling) == "Savings"
        }
        fixture.keychain.deleteStatus = errSecInteractionNotAllowed
        do {
            try await manager.delete(wallet: wallet, access: manager.accessForTesting())
            XCTFail("Expected Keychain deletion to fail")
        } catch is WalletCredentialError {}
        XCTAssertNil(metadata.getWalletName(wallet: sibling))
        XCTAssertNotNil(fixture.keychain.walletData[wallet.id])
        await metadata.reload()
        await fulfillment(of: [refreshed], timeout: 3)
        await metadata.waitForRefresh()
        XCTAssertFalse(metadata.namesReadPending)
        XCTAssertEqual(fixture.mutationCount, 0)
    }

    func testSourceWriteFailureKeepsCleanupAppliedWithoutDeletingMetadata() async throws {
        for operation in RemovalOperation.allCases {
            let fixture = try makeRemovalFixture()
            fixture.keychain.deleteStatus = errSecInteractionNotAllowed
            fixture.keychain.updateStatus = errSecInteractionNotAllowed
            let cleanupApplied = Mutex(false)
            let manager = fixture.manager { _ in
                cleanupApplied.withLock { $0 = true }
                fixture.keychain.events.append("cleanup")
            }
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
            let originalData = fixture.keychain.walletData
            let originalAccounts = wallet.accounts
            let account = wallet.accounts[1]
            try await fixture.metadata.rename(wallet, account: account, to: "Still present") {}
            defer { fixture.clearMetadata() }

            do {
                try await operation.apply(manager: manager, wallet: wallet)
                XCTFail("Expected the source write failure")
            } catch is WalletCredentialError {
            }

            XCTAssertTrue(cleanupApplied.withLock { $0 })
            XCTAssertEqual(fixture.keychain.events, ["cleanup", operation == .wallet ? "delete" : "update"])
            XCTAssertEqual(fixture.keychain.walletData, originalData)
            XCTAssertEqual(manager.wallets.first { $0.id == wallet.id }?.accounts, originalAccounts)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertNotNil(manager.reviewCatalog())
            XCTAssertEqual(fixture.metadata.getAccountName(walletId: wallet.id, account: account), "Still present")
        }
    }

    func testDeletingAndReimportingTheSameKeyRequiresFreshSiteApproval() async throws {
        let fixture = try makeRemovalFixture()
        let key = try XCTUnwrap(WalletStoredKey.importPrivateKey(
            privateKey: Vectors.onePrivateKey, name: "", password: Vectors.walletCoreJSONMnemonicPassword,
            coin: .ethereum
        ))
        fixture.keychain.walletData[fixture.walletID] = try XCTUnwrap(key.exportJSON())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-removal-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: directory)
            fixture.clearMetadata()
        }
        let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory,
            dependencies: storeDependenciesForTesting())
        let manager = fixture.transactionManager(store)
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first { $0.id == fixture.walletID })
        let account = try XCTUnwrap(wallet.accounts.first)
        let descriptor = WalletAccountDescriptor(walletID: wallet.id, account: account)
        let origin = "https://wallet-removal.example"

        try grant(descriptor, in: store, id: 1, origin: origin)
        guard case .snapshot(let granted) = store.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            return XCTFail("Expected the original grant")
        }
        XCTAssertEqual(granted.ethereumAccount, descriptor)

        try await manager.delete(wallet: wallet, access: manager.accessForTesting())
        let reimported = try await manager.addWallet(input: WalletCrypto.hexString(data: Vectors.onePrivateKey), inputPassword: nil, access: manager.accessForTesting())

        XCTAssertNotEqual(reimported.id, wallet.id)
        XCTAssertEqual(reimported.accounts.first?.address.lowercased(), descriptor.normalizedAddress)
        guard case .snapshot(let removed) = store.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            return XCTFail("Expected the disconnected snapshot")
        }
        XCTAssertNil(removed.ethereumAccount)
        XCTAssertGreaterThan(removed.version.revisions.ethereum, granted.version.revisions.ethereum)
        let retry = try connection(in: store, id: 2, origin: origin)
        let retryRequest = try XCTUnwrap(retry.request)
        XCTAssertNil(retryRequest.authorizedAccount)
        let binding = try XCTUnwrap(retry.requestBinding)
        guard case .needsCatalog = await requestProcessorForTesting().prepare(binding, catalog: nil) else {
            return XCTFail("Expected a catalog requirement")
        }
        let catalog = try XCTUnwrap(manager.reviewCatalog())
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
              case .selectAccount = intent.action else {
            return XCTFail("Reimported keys require a fresh site approval")
        }
        XCTAssertTrue(catalog.orderedAccounts.contains { $0.walletId == reimported.id })
    }

    private func connection(in store: ExtensionRequestFileStore, id: Int, origin: String) throws -> ExtensionBridge.Snapshot {
        guard case .snapshot(let authority) = store.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            throw CocoaError(.fileReadUnknown)
        }
        let host = try XCTUnwrap(URL(string: origin)?.host)
        let raw: [String: Any] = [
            "id": id, "name": "requestAccounts", "provider": "ethereum",
            "host": host, "configurationKey": origin,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "admissionDeadline": Int(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000),
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": authority.version.json,
            "body": ["address": "", "chainId": "0x1"],
        ]
        let request = try XCTUnwrap(SafariRequest(json: raw))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(request: request, rawObject: raw, responseOwner: testDocumentResponseOwner),
              case .accepted(let handle, _, _, _, _) = store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil),
              case .found(let snapshot) = store.execution.load(handle: handle) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return snapshot
    }

    private func grant(_ account: WalletAccountDescriptor, in store: ExtensionRequestFileStore, id: Int, origin: String) throws {
        try preparedGrant(account, in: store, id: id, origin: origin)()
    }

    private func preparedGrant(_ account: WalletAccountDescriptor, in store: ExtensionRequestFileStore, id: Int, origin: String) throws -> @Sendable () throws -> Void {
        let initial = try connection(in: store, id: id, origin: origin)
        let approval = try resolvedApprovalForTesting(
            snapshot: initial,
            action: .selectAccount(.init(
                coinType: .ethereum, selectedAccounts: [],
                initiallyConnectedProviders: [], network: AuthorityTestNetworks.ethereum
            )),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: AuthorityTestNetworks.ethereum)),
            accounts: [account.specificAccount], approvedAt: Date()
        )
        guard case .claimed(let claim) = store.execution.claim(handle: initial.handle),
              claim.adoptForExecution(),
              case .authorized(let permit) = store.execution.authorize(claim: claim, approval: approval),
              permit.consumeExecution(),
              let completion = ApprovedCompletion.accountSelection(permit: permit) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return {
            guard store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion) == .persisted else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    private enum RemovalOperation: CaseIterable {
        case wallet, accounts, enabledAccounts

        @MainActor
        func apply(manager: WalletsManager, wallet: WalletSnapshot) async throws {
            switch self {
            case .wallet:
                try await manager.delete(wallet: wallet, access: manager.accessForTesting())
            case .accounts:
                try await manager.update(wallet: wallet, removeAccounts: [wallet.accounts[1]], access: manager.accessForTesting())
            case .enabledAccounts:
                try await manager.update(wallet: wallet, enabledAccounts: [wallet.accounts[0]], access: manager.accessForTesting())
            }
        }
    }

    private func makeRemovalFixture() throws -> RemovalFixture {
        let fixture = try RemovalFixture()
        addTeardownBlock { await fixture.cleanup() }
        return fixture
    }

    private final class RemovalFixture: Sendable {
        let walletID: String
        let siblingID: String
        let ownedAccounts: [WalletAccount]
        let keychain = WalletRemovalKeychainStub()
        private let mutations = Mutex(0)
        var mutationCount: Int { mutations.withLock { $0 } }
        let metadataSuite = "WalletRemovalMetadataTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let metadata: WalletsMetadataService
#if os(iOS) || os(visionOS)
        private let vaultInvalidations = Mutex(0)
        var vaultInvalidationCount: Int { vaultInvalidations.withLock { $0 } }
        private let vaultDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("WalletRemovalVault-\(UUID().uuidString)", isDirectory: true)
        private let vaultHosts = Mutex([SafariApprovalVaultHost]())
#endif

        init(walletID: String = "removal-test-\(UUID().uuidString)", siblingID: String = "removal-sibling-\(UUID().uuidString)") throws {
            self.walletID = walletID
            self.siblingID = siblingID
            let hdWallet = try XCTUnwrap(WalletHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic, passphrase: ""))
            defer { hdWallet.invalidate() }
            ownedAccounts = try XCTUnwrap(hdWallet.ethereumPreviewAccounts(accountRange: 0..<6))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
#if os(iOS) || os(visionOS)
            try FileManager.default.createDirectory(at: vaultDirectory, withIntermediateDirectories: true)
#endif
            metadata = WalletsMetadataService(preferences: Defaults(storage: try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: metadataSuite))))
            let data = try walletData()
            keychain.walletData = [walletID: data, siblingID: data]
        }

        @MainActor
        func manager(clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                     onRevoke: @escaping @Sendable (WalletAuthorityRemoval) throws -> Void) -> WalletsManager {
            transactionManager(WalletSourceMutationStub(onRevoke: onRevoke), clock: clock)
        }

        @MainActor
        func credentials(for manager: WalletsManager, copyMatching: Keychain.CopyMatching? = nil) -> WalletCredentials {
            let store = Keychain(copyMatching: copyMatching ?? keychain.copyMatching)
#if os(iOS) || os(visionOS)
            return WalletCredentials(keychain: store, messages: .testingEnglish, authorityID: manager.authorityID,
                                     vaultHost: manager.approvalVaultHost)
#else
            return WalletCredentials(keychain: store, messages: .testingEnglish, authorityID: manager.authorityID)
#endif
        }

        @MainActor
        func transactionManager(_ mutator: any WalletSourceMutating, metadata: WalletsMetadataService? = nil,
                                copyMatching: Keychain.CopyMatching? = nil,
                                clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> WalletsManager {
            let manager = WalletsManager(
                keychain: Keychain(copyMatching: copyMatching ?? keychain.copyMatching, add: keychain.add,
                                   update: keychain.update, delete: keychain.delete),
                walletSourceMutator: mutator,
                notifications: .init(postLocalChange: {}, postMutation: { [self] in mutations.withLock { $0 += 1 } }, startObserving: { _, _ in },
                    stopObserving: { _ in }, isExternalChange: { _ in false }),
                metadata: metadata ?? self.metadata, clock: clock
            )
#if os(iOS) || os(visionOS)
            let keys = WalletRemovalFixtureVaultKeys(onRemove: { [weak self] in self?.vaultInvalidations.withLock { $0 += 1 } })
            let vault = SafariApprovalVault(fileURL: vaultDirectory.appendingPathComponent(UUID().uuidString), keyStore: keys,
                canEvaluateAuthentication: { _, _ in XCTFail("Source mutation must not authenticate"); return false },
                authentication: { _, _, _ in XCTFail("Source mutation must not authenticate"); return false })
            let host = SafariApprovalVaultHost(vault: vault, defaults: UserDefaultsPreferenceStorage(suiteName: metadataSuite)!,
                integrityKeyStore: keys, sourceSnapshot: { nil })
            vaultHosts.withLock { $0.append(host) }
            manager.approvalVaultHost = host
#endif
            return manager
        }

        func cleanup() async {
            await metadata.waitForRefresh()
#if os(iOS) || os(visionOS)
            for host in vaultHosts.withLock({ $0 }) { await host.waitForReconciliation() }
            try? FileManager.default.removeItem(at: vaultDirectory)
#endif
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removePersistentDomain(forName: metadataSuite)
        }

        func walletData(adding account: WalletAccount? = nil) throws -> Data {
            try walletData(accounts: Array(ownedAccounts.prefix(2)) + (account.map { [$0] } ?? []))
        }

        func walletData(accountCount: Int) throws -> Data {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.walletCoreJSONMnemonicFixture) as? [String: Any])
            object["activeAccounts"] = (0..<accountCount).map { index in
                let account = syntheticAccount(index: index)
                return ["address": account.address, "coin": account.coin.rawValue,
                        "derivationPath": account.derivationPath] as [String: Any]
            }
            return try JSONSerialization.data(withJSONObject: object)
        }

        func walletData(accounts: [WalletAccount]) throws -> Data {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.ownedMnemonicWalletJSON) as? [String: Any])
            object["address"] = accounts.first?.address
            object["activeAccounts"] = accounts.map { account in
                ["address": account.address, "coin": account.coin.rawValue, "derivation": account.derivation.rawValue,
                 "derivationPath": account.derivationPath, "publicKey": account.publicKey,
                 "extendedPublicKey": account.extendedPublicKey] as [String: Any]
            }
            return try JSONSerialization.data(withJSONObject: object)
        }

        func publicationSource(records: [String: Data]? = nil) throws -> SafariApprovalSourceSnapshot {
            let records = records ?? keychain.walletData
            let wallets = try records.keys.sorted().map { id in
                WalletContainer(id: id, key: try XCTUnwrap(WalletStoredKey.importJSON(json: XCTUnwrap(records[id]))))
            }
            return SafariApprovalSourceSnapshot(
                catalog: WalletAccountCatalog(wallets: wallets), password: try XCTUnwrap(keychain.passwordData),
                wallets: try wallets.map { SafariApprovalWalletRecord(walletID: $0.id, storedKeyJSON: try XCTUnwrap(records[$0.id])) }
            )
        }

#if os(iOS) || os(visionOS)
        @MainActor
        func publishVaultWithoutBackgroundWork(for manager: WalletsManager, records: [String: Data]? = nil) throws -> (SafariApprovalVault, MemoryApprovalKeyStore) {
            let keys = MemoryApprovalKeyStore()
            let vault = SafariApprovalVault(fileURL: vaultDirectory.appendingPathComponent(UUID().uuidString), keyStore: keys)
            let records = records ?? keychain.walletData
            var source = try publicationSource(records: records)
            defer { source.resetSecrets() }
            try vault.publish(source: source, integrityKey: Data(repeating: 0xa5, count: 32))
            let catalog = try XCTUnwrap(vault.reviewCatalog())
            XCTAssertEqual(Set(catalog.orderedAccounts.map(\.walletId)), Set(records.keys))
            let host = SafariApprovalVaultHost(vault: vault, defaults: MetadataPreferenceStorage(),
                integrityKeyStore: WalletRemovalFixtureVaultKeys(onRemove: {}), sourceSnapshot: manager.makeSafariApprovalSourceReader())
            vaultHosts.withLock { $0.append(host) }
            manager.approvalVaultHost = host
            return (vault, keys)
        }
#endif

        func syntheticAccount(index: Int) -> WalletAccount {
            WalletAccount(
                address: index == 1 ? Vectors.oneEthereumAddress : Vectors.sequentialEthereumAddress,
                coin: .ethereum, derivation: .custom, derivationPath: "m/44'/60'/0'/0/\(index)",
                publicKey: "", extendedPublicKey: ""
            )
        }

        func persistedWallet() throws -> WalletSnapshot {
            let data = try XCTUnwrap(keychain.walletData[walletID])
            let key = try XCTUnwrap(WalletStoredKey.importJSON(json: data))
            return WalletSnapshot(WalletContainer(id: walletID, key: key))
        }

        deinit { UserDefaults.standard.removePersistentDomain(forName: metadataSuite) }

        func clearMetadata() {
            UserDefaults.standard.removePersistentDomain(forName: metadataSuite)
        }
    }
}

private final class WalletRemovalKeychainStub: Sendable {
    private let walletPrefix = "org.lil.wallet.wallet."
    private struct State: Sendable {
        var walletData: [String: Data] = [:]
        var passwordData: Data? = Vectors.walletCoreJSONMnemonicPassword
        var events: [String] = []
        var walletReadStatus: OSStatus = errSecSuccess
        var addStatus: OSStatus = errSecSuccess
        var deleteStatus: OSStatus = errSecSuccess
        var updateStatus: OSStatus = errSecSuccess
        var beforeWalletRead: (@Sendable (String) -> Void)? = nil
        var beforeWalletWrite: (@Sendable () -> Void)? = nil
    }
    private let state = Mutex(State())

    var walletData: [String: Data] {
        get { state.withLock { $0.walletData } }
        set { state.withLock { $0.walletData = newValue } }
    }

    var passwordData: Data? {
        get { state.withLock { $0.passwordData } }
        set { state.withLock { $0.passwordData = newValue } }
    }

    var events: [String] {
        get { state.withLock { $0.events } }
        set { state.withLock { $0.events = newValue } }
    }

    var walletReadStatus: OSStatus {
        get { state.withLock { $0.walletReadStatus } }
        set { state.withLock { $0.walletReadStatus = newValue } }
    }

    var deleteStatus: OSStatus {
        get { state.withLock { $0.deleteStatus } }
        set { state.withLock { $0.deleteStatus = newValue } }
    }

    var addStatus: OSStatus {
        get { state.withLock { $0.addStatus } }
        set { state.withLock { $0.addStatus = newValue } }
    }

    var updateStatus: OSStatus {
        get { state.withLock { $0.updateStatus } }
        set { state.withLock { $0.updateStatus = newValue } }
    }

    var beforeWalletRead: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.beforeWalletRead } }
        set { state.withLock { $0.beforeWalletRead = newValue } }
    }

    var beforeWalletWrite: (@Sendable () -> Void)? {
        get { state.withLock { $0.beforeWalletWrite } }
        set { state.withLock { $0.beforeWalletWrite = newValue } }
    }

    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        let query = query as NSDictionary
        if query[kSecReturnAttributes as String] as? Bool == true {
            result?.pointee = walletData.keys.sorted().map {
                [kSecAttrAccount as String: walletPrefix + $0]
            } as CFArray
            return errSecSuccess
        }
        guard let key = query[kSecAttrAccount as String] as? String else { return errSecItemNotFound }
        if key == "org.lil.wallet.password" {
            guard let passwordData else { return errSecItemNotFound }
            result?.pointee = passwordData as CFData
            return errSecSuccess
        }
        guard key.hasPrefix(walletPrefix) else { return errSecItemNotFound }
        let id = String(key.dropFirst(walletPrefix.count))
        beforeWalletRead?(id)
        let status = walletReadStatus
        guard status == errSecSuccess else { return status }
        guard let data = walletData[id] else {
            return errSecItemNotFound
        }
        result?.pointee = data as CFData
        return errSecSuccess
    }

    func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        let attributes = attributes as NSDictionary
        guard let key = attributes[kSecAttrAccount as String] as? String,
              key.hasPrefix(walletPrefix), let data = attributes[kSecValueData as String] as? Data else {
            return errSecParam
        }
        state.withLock { $0.events.append("add") }
        beforeWalletWrite?()
        let id = String(key.dropFirst(walletPrefix.count))
        return state.withLock { state in
            guard state.addStatus == errSecSuccess else { return state.addStatus }
            guard state.walletData[id] == nil else { return errSecDuplicateItem }
            state.walletData[id] = data
            return errSecSuccess
        }
    }

    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        events.append("update")
        beforeWalletWrite?()
        guard updateStatus == errSecSuccess else { return updateStatus }
        let query = query as NSDictionary
        let attributes = attributes as NSDictionary
        guard let key = query[kSecAttrAccount as String] as? String,
              key.hasPrefix(walletPrefix), let data = attributes[kSecValueData as String] as? Data else {
            return errSecParam
        }
        let id = String(key.dropFirst(walletPrefix.count))
        guard walletData[id] != nil else { return errSecItemNotFound }
        walletData[id] = data
        return errSecSuccess
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        events.append("delete")
        beforeWalletWrite?()
        guard deleteStatus == errSecSuccess else { return deleteStatus }
        let query = query as NSDictionary
        guard let key = query[kSecAttrAccount as String] as? String, key.hasPrefix(walletPrefix) else { return errSecParam }
        return walletData.removeValue(forKey: String(key.dropFirst(walletPrefix.count))) == nil ? errSecItemNotFound : errSecSuccess
    }
}

@MainActor
final class WalletSigningScopeTests: XCTestCase {

    private let walletID = "approved-wallet"

    func testFailedPreparationRetiresSourceWithoutConsumingMismatchedPermit() async throws {
        let approved = descriptor()
        let alternatives = [
            WalletAccountDescriptor(walletID: "other-wallet", account: approved.account),
            descriptor(address: Vectors.oneEthereumAddress),
            descriptor(path: "m/44'/60'/0'/0/1"),
            WalletAccountDescriptor(walletID: walletID, account: solanaAccount()),
        ]
        for alternative in alternatives {
            let backing = SigningProbe()
            let access = requestAccess(approved: approved, backing: backing)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: alternative)
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
            XCTAssertTrue(backing.operations.isEmpty)
            XCTAssertEqual(backing.retirements, 1)
            XCTAssertFalse(access.validateCurrent())
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: try approvedWalletSigningPermitForTesting(approvedAccount: approved)))

            let matchingBacking = SigningProbe()
            let matching = requestAccess(approved: alternative, backing: matchingBacking)
            let signer = try await boundWalletSigningSessionForTesting(matching, permit: permit)
            guard case .success = await signer.sign() else {
                return XCTFail("A rejected preparation must leave the permit available to its matching source")
            }
            XCTAssertEqual(matchingBacking.operations.map(\.approvedAccount), [alternative])
            XCTAssertEqual(matchingBacking.operations.first?.handle, permit.handle)
            XCTAssertEqual(matchingBacking.operations.first?.deadline, permit.signingDeadline)
        }
    }

    func testAccountIdentityNormalizesEthereumCaseAndIgnoresPublicMetadata() async throws {
        let approved = descriptor()
        let reconstructed = WalletAccount(
            address: approved.account.address.uppercased(),
            coin: .ethereum,
            derivation: .default,
            derivationPath: approved.derivationPath,
            publicKey: "different-public-metadata",
            extendedPublicKey: "different-extended-metadata"
        )
        let accessPreparation = requestAccess(approved: approved, backing: SigningProbe())
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: walletID, account: reconstructed)
        )
        let access = try await boundWalletSigningSessionForTesting(accessPreparation, permit: permit)
        XCTAssertEqual(access.approvedAccount, approved)
    }

    func testPreparationPreservesSolanaAddressCase() async throws {
        let account = solanaAccount()
        let approved = WalletAccountDescriptor(walletID: walletID, account: account)
        let accessPreparation = requestAccess(approved: approved, backing: SigningProbe())
        let changed = WalletAccountDescriptor(
            walletID: walletID,
            coin: .solana,
            normalizedAddress: account.address.replacingOccurrences(of: "C", with: "c"),
            derivationPath: account.derivationPath
        )
        XCTAssertTrue(changed.isValid)
        let changedPermit = try approvedWalletSigningPermitForTesting(approvedAccount: changed)
        assertWalletSigningSessionUnavailableForTesting(await accessPreparation.consume(permit: changedPermit))
        XCTAssertFalse(accessPreparation.validateCurrent())
        let matching = requestAccess(approved: changed, backing: SigningProbe())
        let changedAccess = try await boundWalletSigningSessionForTesting(matching, permit: changedPermit)
        XCTAssertEqual(changedAccess.approvedAccount, changed)
        let fresh = requestAccess(approved: approved, backing: SigningProbe())
        let access = try await boundWalletSigningSessionForTesting(fresh, permit: try approvedWalletSigningPermitForTesting(approvedAccount: approved))
        XCTAssertEqual(access.approvedAccount, approved)
    }

    func testAccessAndSignerAreSingleUseAfterSuccessAndFailure() async throws {
        for succeeds in [false, true] {
            let backing = SigningProbe()
            backing.failure = succeeds ? nil : .failedToSign
            let access = requestAccess(approved: descriptor(), backing: backing)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())

            let signer = try await boundWalletSigningSessionForTesting(access, permit: permit)
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
            _ = await signer.sign()
            assertUnavailable(await signer.sign())
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
            XCTAssertEqual(backing.operations.count, 1)
            XCTAssertEqual(backing.retirements, 1)
        }
    }

    func testOwnerInvalidationBeforeSigningReleasesAuthorization() async throws {
        for invalidateAccess in [false, true] {
            let backing = SigningProbe()
            let access = requestAccess(approved: descriptor(), backing: backing)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())

            if invalidateAccess {
                access.invalidate()
                assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
                XCTAssertFalse(access.validateCurrent())
                let matching = requestAccess(approved: descriptor(), backing: SigningProbe())
                _ = try await boundWalletSigningSessionForTesting(matching, permit: permit)
            } else {
                let signer = try await boundWalletSigningSessionForTesting(access, permit: permit)
                signer.invalidate()
                assertUnavailable(await signer.sign())
                assertUnavailable(await signer.sign())
            }
            XCTAssertEqual(backing.retirements, 1)
            XCTAssertTrue(backing.operations.isEmpty)
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
            XCTAssertEqual(backing.retirements, 1)
        }
    }

    func testPreparationInvalidationAfterTransferDoesNotInvalidateBoundSession() async throws {
        let backing = SigningProbe()
        let access = requestAccess(approved: descriptor(), backing: backing)
        let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())
        let signer = try await boundWalletSigningSessionForTesting(access, permit: permit)

        access.invalidate()
        XCTAssertFalse(access.validateCurrent())
        assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
        XCTAssertEqual(backing.retirements, 0)
        guard case .success = await signer.sign() else {
            return XCTFail("The bound session must own the transferred source")
        }
        XCTAssertEqual(backing.operations.count, 1)
        XCTAssertEqual(backing.retirements, 1)
        signer.invalidate()
        XCTAssertEqual(backing.retirements, 1)
    }

    func testConcurrentSigningConsumesAuthorizationBeforeSuspension() async throws {
        let backing = SigningProbe()
        let started = expectation(description: "Signing started")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        backing.beforeReturn = {
            started.fulfill()
            await release.wait()
        }
        let access = requestAccess(approved: descriptor(), backing: backing)

        let signer = try await boundWalletSigningSessionForTesting(access, permit: try approvedWalletSigningPermitForTesting(approvedAccount: descriptor()))
        let first = Task { await signer.sign() }
        await fulfillment(of: [started], timeout: 1)
        assertUnavailable(await signer.sign())
        XCTAssertEqual(backing.operations.count, 1)
        release.resolve(())
        _ = await first.value
    }

    func testConcurrentSigningCannotReuseAuthorizationDuringEitherAuthorityCheck() async throws {
        for suspendedCheck in 1...2 {
            let backing = SigningProbe()
            let checking = expectation(description: "Authority check \(suspendedCheck) started")
            let sourceCheck = WalletSigningSourceCheckGate(started: checking)
            defer { sourceCheck.release() }
            let access = requestAccess(approved: descriptor(), backing: backing, isCurrent: sourceCheck.check)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())

            let signer = try await boundWalletSigningSessionForTesting(access, permit: permit)
            sourceCheck.arm(check: suspendedCheck)
            let first = Task { await signer.sign() }
            await fulfillment(of: [checking], timeout: 1)
            assertUnavailable(await signer.sign())
            XCTAssertEqual(backing.operations.count, suspendedCheck - 1)
            XCTAssertEqual(backing.retirements, 0)
            sourceCheck.release()
            guard case .success = await first.value else {
                return XCTFail("The original signing call must retain its authorization")
            }
            XCTAssertEqual(backing.operations.count, 1)
            XCTAssertEqual(backing.retirements, 1)
        }
    }

    func testAuthoritySuspensionCannotOutliveAuthorizationBeforeOrAfterSigning() async throws {
        enum Interruption: CaseIterable {
            case expired, invalidated, canceled, sourceChanged
        }
        for suspendedCheck in 1...2 {
            for interruption in Interruption.allCases {
                let start = Date()
                var now = start
                let checking = expectation(description: "Authority check \(suspendedCheck): \(interruption)")
                let sourceCheck = WalletSigningSourceCheckGate(started: checking)
                defer { sourceCheck.release() }
                let backing = SigningProbe()
                let access = requestAccess(
                    approved: descriptor(), backing: backing, deadline: start.addingTimeInterval(1),
                    isCurrent: sourceCheck.check, clock: { now }
                )
                let permit = try approvedWalletSigningPermitForTesting(
                    approvedAccount: descriptor(), deadline: start.addingTimeInterval(1)
                )

                let signer = try await boundWalletSigningSessionForTesting(access, permit: permit)
                sourceCheck.arm(check: suspendedCheck)
                let signing = Task { await signer.sign() }
                await fulfillment(of: [checking], timeout: 1)
                switch interruption {
                case .expired: now = start.addingTimeInterval(1)
                case .invalidated: signer.invalidate()
                case .canceled: signing.cancel()
                case .sourceChanged: sourceCheck.invalidateSource()
                }
                if interruption == .invalidated || interruption == .canceled {
                    XCTAssertEqual(backing.retirements, 1)
                }
                sourceCheck.release()
                assertUnavailable(await signing.value)
                assertUnavailable(await signer.sign())
                XCTAssertEqual(backing.operations.count, suspendedCheck - 1)
                XCTAssertEqual(backing.retirements, 1)
                signer.invalidate()
                access.invalidate()
                XCTAssertEqual(backing.retirements, 1)
            }
        }
    }

    func testExpiryBeforeSigningNeverReachesBacking() async throws {
        let start = Date()
        var now = start
        let backing = SigningProbe()
        let access = requestAccess(approved: descriptor(), backing: backing, deadline: start.addingTimeInterval(1), clock: { now })

        let signer = try await boundWalletSigningSessionForTesting(access, permit: try approvedWalletSigningPermitForTesting(
            approvedAccount: descriptor(), deadline: start.addingTimeInterval(1)
        ))
        now = start.addingTimeInterval(1)
        assertUnavailable(await signer.sign())
        now = start
        assertUnavailable(await signer.sign())
        XCTAssertTrue(backing.operations.isEmpty)
    }

    func testCancellationBeforeSigningConsumesAuthorizationWithoutBackingAccess() async throws {
        let backing = SigningProbe()
        let access = requestAccess(approved: descriptor(), backing: backing)

        let signer = try await boundWalletSigningSessionForTesting(access, permit: try approvedWalletSigningPermitForTesting(approvedAccount: descriptor()))
        let task = Task { await signer.sign() }
        task.cancel()
        assertUnavailable(await task.value)
        assertUnavailable(await signer.sign())
        XCTAssertTrue(backing.operations.isEmpty)
    }

    func testInvalidationExpiryAndCancellationDiscardInFlightResults() async throws {
        for interruption in 0..<4 {
            let start = Date()
            var now = start
            let current = Mutex(true)
            let backing = SigningProbe()
            let started = expectation(description: "Signing started")
            let release = TestGate<Void>()
            defer { release.resolve(()) }
            backing.beforeReturn = {
                started.fulfill()
                await release.wait()
            }
            let access = requestAccess(
                approved: descriptor(), backing: backing, deadline: start.addingTimeInterval(1),
                isCurrent: { current.withLock { $0 } }, clock: { now }
            )

            let signer = try await boundWalletSigningSessionForTesting(access, permit: try approvedWalletSigningPermitForTesting(
                approvedAccount: descriptor(), deadline: start.addingTimeInterval(1)
            ))
            let signing = Task { await signer.sign() }
            await fulfillment(of: [started], timeout: 1)
            switch interruption {
            case 0: signer.invalidate()
            case 1: now = start.addingTimeInterval(1)
            case 2: signing.cancel()
            default: current.withLock { $0 = false }
            }
            if interruption == 0 || interruption == 2 {
                XCTAssertEqual(backing.retirements, 1)
            }
            release.resolve(())
            assertUnavailable(await signing.value)
            assertUnavailable(await signer.sign())
            XCTAssertEqual(backing.operations.count, 1)
        }
    }

    func testSigningConsumptionDoesNotConsumeExecutionLease() async throws {
        let backing = SigningProbe()
        let access = requestAccess(approved: descriptor(), backing: backing)

        let signer = try await boundWalletSigningSessionForTesting(access, permit: try approvedWalletSigningPermitForTesting(approvedAccount: descriptor()))
        _ = await signer.sign()
        let firstCommit = await signer.takeCommit()
        let firstLease = try walletCommitLeaseForTesting(firstCommit)
        firstLease.release()
        let secondCommit = await signer.takeCommit()
        assertWalletCommitUnavailableForTesting(secondCommit)
        assertUnavailable(await signer.sign())
    }

    func testStaleAndInvalidScopesDoNotConsumePermit() async throws {
        let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())
        for approved in [
            WalletAccountDescriptor(walletID: "", account: descriptor().account),
            descriptor(address: "0x1234"),
            descriptor(path: ""),
        ] {
            let backing = SigningProbe()
            let access = requestAccess(approved: approved, backing: backing)
            assertWalletSigningSessionUnavailableForTesting(await access.consume(permit: permit))
            XCTAssertTrue(backing.operations.isEmpty)
            XCTAssertEqual(backing.retirements, 1)
        }
        let backing = SigningProbe()
        let stale = requestAccess(approved: descriptor(), backing: backing, isCurrent: { false })
        assertWalletSigningSessionUnavailableForTesting(await stale.consume(permit: permit))
        XCTAssertTrue(backing.operations.isEmpty)
        XCTAssertEqual(backing.retirements, 1)
        let current = requestAccess(approved: descriptor(), backing: SigningProbe())
        let signer = try await boundWalletSigningSessionForTesting(current, permit: permit)
        XCTAssertEqual(signer.approvedAccount, descriptor())
    }

    func testSourceRevocationDuringKeyDerivationPreventsSigning() async throws {
        enum Revocation: CaseIterable { case permission, wallet, credential }
        for revocation in Revocation.allCases {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: walletID)]
            reader.walletData = [walletID: Vectors.walletCoreJSONPrivateKeyFixture]
            reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
            let derivationStarted = expectation(description: "Key derivation suspended")
            let gate = TestGate<Void>()
            let key = try XCTUnwrap(WalletPrivateKey(data: Vectors.walletCoreJSONPrivateKeyData))
            let manager = WalletsManager(
                keychain: Keychain(copyMatching: reader.copyMatching),
                keyDerivation: .init(derive: { _, _ in
                    derivationStarted.fulfill()
                    await gate.wait()
                    return key
                })
            )
            await assertWalletReload(manager)
            let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
            let approved = WalletAccountDescriptor(walletID: walletID, account: account)
            let fixture = try ApprovedExecutionTestFixture()
            let permit = try sourceSigningPermit(in: fixture, account: approved)
            let sessionPreparation = WalletSigningPreparation.fromSource(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager
            )
            let session = try await boundWalletSigningSessionForTesting(sessionPreparation, permit: permit)
            let signing = Task { await session.sign() }
            await fulfillment(of: [derivationStarted], timeout: 2)

            switch revocation {
            case .permission:
                guard case .snapshot(let authority) = fixture.store.configurationSnapshot(
                    configurationKey: "https://wallet.example", profileIdentifier: nil
                ), case .revoked = fixture.store.revoke(
                    configurationKey: "https://wallet.example", provider: .ethereum,
                    attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), expected: authority.version, profileIdentifier: nil
                ) else {
                    gate.resolve(())
                    _ = await signing.value
                    return XCTFail("Expected authority revocation during derivation")
                }
            case .wallet:
                reader.walletData[walletID] = nil
            case .credential:
                reader.passwordData = Data("replacement".utf8)
            }
            gate.resolve(())

            assertUnavailable(await signing.value)
            assertUnavailable(await session.sign())
        }
    }

    func testCancellationRetiresSourceCredentialBeforeSuspendedDerivationReturns() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: walletID)]
        reader.walletData = [walletID: Vectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let started = expectation(description: "Derivation owns its source credential")
        let gate = TestGate<Void>()
        let retainedCredential = Mutex<SecretBytes?>(nil)
        let key = try XCTUnwrap(WalletPrivateKey(data: Vectors.walletCoreJSONPrivateKeyData))
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), keyDerivation: .init(derive: { source, _ in
            retainedCredential.withLock { $0 = source.password }
            started.fulfill()
            await gate.wait()
            return key
        }))
        await assertWalletReload(manager)
        let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account)
        )
        let preparation = WalletSigningPreparation.fromSource(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager
        )
        let signer = try await boundWalletSigningSessionForTesting(preparation, permit: permit)
        let signing = Task { await signer.sign() }
        await fulfillment(of: [started], timeout: 2)

        signing.cancel()

        let credential = try XCTUnwrap(retainedCredential.withLock { $0 })
        XCTAssertFalse(credential.isAvailable)
        XCTAssertThrowsError(try credential.withUnsafeBytes { _ in XCTFail("Canceled source remained readable") })
        gate.resolve(())
        assertUnavailable(await signing.value)
        XCTAssertTrue(key.publicKeyData(coin: .ethereum).isEmpty)
    }

    func testFailedKeyDerivationRetiresItsOwnedSourceCredential() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: walletID)]
        reader.walletData = [walletID: Vectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let retainedCredential = Mutex<SecretBytes?>(nil)
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), keyDerivation: .init(derive: { source, _ in
            retainedCredential.withLock { $0 = source.password }
            throw WalletKeyStoreError.invalidPassword
        }))
        await assertWalletReload(manager)
        let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account)
        )
        let preparation = WalletSigningPreparation.fromSource(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager
        )
        let signer = try await boundWalletSigningSessionForTesting(preparation, permit: permit)

        guard case .failure(.failedToSign) = await signer.sign() else {
            return XCTFail("Expected the injected derivation failure")
        }

        let credential = try XCTUnwrap(retainedCredential.withLock { $0 })
        XCTAssertFalse(credential.isAvailable)
        XCTAssertThrowsError(try credential.withUnsafeBytes { _ in XCTFail("Failed derivation retained its source credential") })
    }

    func testPermissionRevocationDuringSigningDiscardsResult() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let permit = try sourceSigningPermit(in: fixture, account: descriptor())
        let signingStarted = expectation(description: "Signing started before revocation")
        let gate = TestGate<Void>()
        let backing = SigningProbe()
        backing.beforeReturn = {
            signingStarted.fulfill()
            await gate.wait()
        }
        let sessionPreparation = makeWalletSigningPreparationForTesting(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
            isCurrent: { true },
            sign: { operation, _ in await backing.sign(operation) },
            retireSigningMaterial: { backing.retireSigningMaterial() },
            commit: .native
        )
        let session = try await boundWalletSigningSessionForTesting(sessionPreparation, permit: permit)
        let signing = Task { await session.sign() }
        await fulfillment(of: [signingStarted], timeout: 2)
        guard case .snapshot(let authority) = fixture.store.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ), case .revoked = fixture.store.revoke(
            configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            expected: authority.version, profileIdentifier: nil
        ) else {
            gate.resolve(())
            _ = await signing.value
            return XCTFail("Expected permission revocation while signing was suspended")
        }
        gate.resolve(())

        assertUnavailable(await signing.value)
        assertUnavailable(await session.sign())
        XCTAssertEqual(backing.operations.count, 1)
        XCTAssertEqual(backing.retirements, 1)
    }


    private func sourceSigningPermit(
        in fixture: ApprovedExecutionTestFixture,
        account: WalletAccountDescriptor
    ) throws -> ExtensionBridge.ApprovedExecutionPermit {
        try fixture.establishGrant(account)
        let snapshot = try fixture.enqueue(
            id: 1, name: "signPersonalMessage", provider: .ethereum,
            body: ["address": account.normalizedAddress, "chainId": "0x1", "object": ["data": "0x01"]]
        )
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount]
        )
        guard case .approval(let intent) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: try XCTUnwrap(snapshot.requestBinding), catalog: catalog) else {
            throw CocoaError(.coderInvalidValue)
        }
        let permit = try fixture.authorize(
            snapshot: snapshot, action: intent.action,
            decision: .message(.init(approvedAccount: account, solanaCluster: nil))
        )
        XCTAssertTrue(permit.consumeExecution())
        return permit
    }

    func testSourceSignerSignsOnceAndReturnsVerifiableSignature() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: walletID)]
        reader.walletData = [walletID: Vectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account)
        )
        let initialWalletReads = reader.walletReadCount
        let initialPasswordReads = reader.passwordReadCount
        let signerPreparation = WalletSigningPreparation.fromSource(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager
        )
        XCTAssertTrue(signerPreparation.validateCurrent())
        XCTAssertEqual(reader.walletReadCount, initialWalletReads)
        XCTAssertEqual(reader.passwordReadCount, initialPasswordReads)
        let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
        XCTAssertEqual(reader.walletReadCount, initialWalletReads)
        XCTAssertEqual(reader.passwordReadCount, initialPasswordReads)
        try assertWalletSigningSuccessForTesting(await signer.sign(), permit: permit, account: account)
        XCTAssertGreaterThan(reader.walletReadCount, initialWalletReads)
        XCTAssertGreaterThan(reader.passwordReadCount, initialPasswordReads)
        let completedReads = reader.walletReadCount
        let completedPasswordReads = reader.passwordReadCount
        assertUnavailable(await signer.sign())
        XCTAssertEqual(reader.walletReadCount, completedReads)
        XCTAssertEqual(reader.passwordReadCount, completedPasswordReads)
    }

    func testSourceSignerRejectsWalletRemovalBeforeDerivationOrReturningSignature() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Vectors.walletCoreJSONPrivateKeyData))
        for walletRead in [1, 3] {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: walletID)]
            reader.walletData = [walletID: Vectors.walletCoreJSONPrivateKeyFixture]
            reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
            let checking = expectation(description: "Source wallet read \(walletRead) started")
            let sourceCheck = WalletSigningSourceCheckGate(started: checking)
            defer { sourceCheck.release() }
            let walletKey = "org.lil.wallet.wallet.\(walletID)"
            let derivations = Mutex(0)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                let attributes = query as NSDictionary
                if attributes[kSecAttrAccount as String] as? String == walletKey {
                    _ = sourceCheck.check()
                }
                return reader.copyMatching(query, result)
            }), keyDerivation: .init(derive: { _, _ in
                derivations.withLock { $0 += 1 }
                return key
            }))
            await assertWalletReload(manager)
            let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
            let permit = try approvedWalletSigningPermitForTesting(
                approvedAccount: WalletAccountDescriptor(walletID: walletID, account: account)
            )
            let initialWalletReads = reader.walletReadCount
            let initialPasswordReads = reader.passwordReadCount
            let signerPreparation = WalletSigningPreparation.fromSource(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager
            )
            let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
            sourceCheck.arm(check: walletRead)
            let signing = Task { await signer.sign() }
            await fulfillment(of: [checking], timeout: 2)
            reader.walletData[walletID] = nil
            sourceCheck.release()

            assertUnavailable(await signing.value)
            // The inventory still lists the missing record, so its independent refresh must finish first.
            await expectEventually { manager.loadState == .failed(.unavailable) }
            XCTAssertEqual(reader.walletReadCount, initialWalletReads + walletRead + 1)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: try XCTUnwrap(manager.wallets.first)))
            XCTAssertEqual(reader.passwordReadCount > initialPasswordReads, walletRead == 3)
            XCTAssertEqual(derivations.withLock { $0 }, walletRead == 1 ? 0 : 1)
            let completedReads = reader.walletReadCount
            let completedPasswordReads = reader.passwordReadCount
            assertUnavailable(await signer.sign())
            XCTAssertEqual(reader.walletReadCount, completedReads)
            XCTAssertEqual(reader.passwordReadCount, completedPasswordReads)
        }
    }

    func testSourceSignerRejectsMissingAccountAndExpiredPermit() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        let start = Date()
        let permit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor(), deadline: start)
        let expired = WalletSigningPreparation.fromSource(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)), walletsManager: manager, clock: { start }
        )
        assertWalletSigningSessionUnavailableForTesting(await expired.consume(permit: permit))
        XCTAssertFalse(expired.validateCurrent())
        assertWalletSigningSessionUnavailableForTesting(await expired.consume(permit: permit))
        let missingPermit = try approvedWalletSigningPermitForTesting(approvedAccount: descriptor())
        let missingPreparation = WalletSigningPreparation.fromSource(
            scope: try XCTUnwrap(WalletSigningScope(permit: missingPermit)), walletsManager: manager
        )
        let missing = try await boundWalletSigningSessionForTesting(missingPreparation, permit: missingPermit)
        assertUnavailable(await missing.sign())
        XCTAssertEqual(reader.passwordReadCount, 0)
    }

    func testSigningAuthorizationRequiresPayloadCoinAndValidatedBroadcastCluster() throws {
        let solana = WalletAccountDescriptor(walletID: walletID, account: solanaAccount())
        let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: solana.normalizedAddress))
        let message = SolanaMessageFixture.wireMessage(
            accountKeys: [publicKey], bodyAfterBlockhash: Data.encodeLength(0)
        )
        let encodedMessage = WalletCrypto.base58Encode(data: message)
        let transaction = try SolanaSigner().preparedTransactionMessageForSigning(
            message: encodedMessage, publicKey: solana.normalizedAddress
        ).get()
        let legacy = try SolanaSigner().preparedLegacySignAndSendTransaction(
            message: encodedMessage, publicKey: solana.normalizedAddress
        ).get()
        let serialized = try SolanaSigner().preparedSerializedTransactionForSignAndSend(
            serializedTransaction: WalletCrypto.base58Encode(data: Data([1]) + Data(repeating: 0, count: 64) + message),
            publicKey: solana.normalizedAddress
        ).get()
        let options = try SolanaSigner.preparedSendOptions(from: [:]).get()
        let cases: [(SignMessageAction.Payload, WalletCoin, Bool)] = [
            (.signature(.ethereumPersonalMessage(walletSigningTestMessage)), .ethereum, false),
            (.signature(.ethereumTypedData(try XCTUnwrap(PreparedEthereumTypedData(json: Vectors.typedDataJSON)))), .ethereum, false),
            (.signature(.solanaMessage(walletSigningTestMessage)), .solana, false),
            (.signature(.solanaTransaction(transaction)), .solana, false),
            (.signature(.solanaTransactions([transaction])), .solana, false),
            (.solanaLegacyBroadcast(legacy, options), .solana, true),
            (.solanaSerializedBroadcast(serialized, options), .solana, true),
        ]
        for approved in [descriptor(), solana] {
            let fixture = try ApprovedExecutionTestFixture()
            try fixture.establishGrant(approved)
            let snapshot = try fixture.enqueue(
                id: 1, name: approved.coin == .ethereum ? "signPersonalMessage" : "signMessage",
                provider: approved.coin == .ethereum ? .ethereum : .solana,
                body: approved.coin == .ethereum
                    ? ["address": approved.normalizedAddress, "chainId": "0x1", "object": ["data": "01"]]
                    : ["publicKey": approved.normalizedAddress, "object": ["params": ["message": "01"]]]
            )
            for (payload, coin, requiresCluster) in cases {
                for cluster: Solana.Cluster? in [nil, .devnet] {
                    let action = SignMessageAction(
                        subject: .signMessage, walletId: approved.walletID,
                        account: approved.account, meta: "", payload: payload,
                        solanaEndpoints: AuthorityTestSolanaEndpoints().snapshot
                    )
                    let result = DappApprovalValidator.resolve(
                        action: .approveMessage(action),
                        decision: .message(.init(approvedAccount: approved, solanaCluster: cluster)),
                        context: .init(
                            accounts: [.init(walletId: action.walletId, account: action.account)]
                        )
                    )
                    let validCluster = requiresCluster == (cluster != nil)
                    switch result {
                    case .success:
                        XCTAssertTrue(validCluster)
                        if approved.coin == coin {
                            let permit = try approvedWalletSigningPermitForTesting(
                                approvedAccount: approved, payload: payload
                            )
                            XCTAssertEqual(try XCTUnwrap(WalletSigningScope(permit: permit)).approvedAccount, approved)
                        } else {
                            let intent = try reviewIntentForTesting(
                                binding: XCTUnwrap(snapshot.requestBinding), action: .approveMessage(action)
                            )
                            guard case .approveMessage(let canonical) = intent.action else {
                                return XCTFail("Expected the canonical stored message")
                            }
                            XCTAssertEqual(canonical.payload.coin, approved.coin)
                            XCTAssertNotEqual(canonical.payload.coin, coin)
                        }
                    case .failure:
                        XCTAssertFalse(validCluster)
                    }
                }
            }
        }
    }

    func testEthereumSigningModesUseTheCapturedPayload() async throws {
        let cases: [(SignMessageAction.Payload, String)] = [
            (.signature(.ethereumPersonalMessage(Vectors.ethereumPersonalMessage)), Vectors.ethereumPersonalMessageSignature),
            (.signature(.ethereumTypedData(try XCTUnwrap(PreparedEthereumTypedData(json: Vectors.typedDataJSON)))), Vectors.ethereumTypedDataSignature),
        ]
        for (payload, expectedSignature) in cases {
            let (account, access) = try unlockedSigningAccess(coin: .ethereum, key: Vectors.ethereumSignerPrivateKey)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: account, payload: payload)
            let signerPreparation = makeWalletSigningPreparationForTesting(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
                isCurrent: { true },
                sign: { operation, source in await access.sign(operation, validating: source) },
                retireSigningMaterial: { access.invalidate() },
                commit: .native
            )
            let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
            let response = try walletSigningResponseForTesting(await signer.sign().get(), permit: permit)
            let signature = try XCTUnwrap(response.json(messages: .testingEnglish)["result"] as? String)
            XCTAssertEqual(signature, expectedSignature)
            assertUnavailable(await signer.sign())
        }
    }

    func testCryptographicFailureConsumesTheAttachedSigner() async throws {
        let (account, access) = try unlockedSigningAccess(coin: .ethereum, key: Vectors.ethereumSignerPrivateKey)
        let permit = try approvedWalletSigningPermitForTesting(
            approvedAccount: account,
            payload: .signature(.ethereumTypedData(try XCTUnwrap(PreparedEthereumTypedData(json: Vectors.typedDataJSON))))
        )
        let signerPreparation = makeWalletSigningPreparationForTesting(
            scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
            isCurrent: { true },
            sign: { operation, source in await access.sign(operation, validating: source) },
            retireSigningMaterial: { access.invalidate() },
            commit: .native
        )
        let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
        let hooks = AuthorityExecutionHooks(checkpoint: { _, _ in }, event: { event in
            if event.kind == .signingStarted { access.invalidate() }
        })
        let result = await AuthorityExecutionHooks.$current.withValue(hooks) { await signer.sign() }
        guard case .failure(.failedToSign) = result else {
            return XCTFail("Expected invalidated key material to fail signing")
        }
        assertUnavailable(await signer.sign())
    }

    func testEthereumTransactionCapturesFinalNonceAndFees() async throws {
        let cases: [(PreparedTransactionFee, PreparedTransactionFee)] = [
            (.legacy(gasPrice: 10), .legacy(gasPrice: 20)),
            (.eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 10),
             .eip1559(maxPriorityFeePerGas: 3, maxFeePerGas: 20)),
        ]
        for (initialFee, finalFee) in cases {
            let (account, access) = try unlockedSigningAccess(coin: .ethereum, key: Vectors.ethereumSignerPrivateKey)
            let network = ResolvedEthereumNetwork(network: EthereumNetwork(
                chainId: 10, name: "Approved network", symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://approved.example/rpc")!),
                isTestnet: true, mightShowPrice: false, explorer: nil
            ), source: .custom)
            let original = TransactionDraft(
                id: UUID(), from: account.normalizedAddress,
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x0", gas: "0x5208", value: "0x1", data: "0x",
                feeIntent: initialFee.intent, preparedFee: initialFee
            )
            var final = original
            final.nonce = "0x7"
            final.replacePreparedFee(finalFee, provenance: original.feeProvenance)
            var parameters: [String: Any] = [
                "from": account.normalizedAddress,
                "to": "0x0000000000000000000000000000000000000002",
                "nonce": "0x0", "gas": "0x5208", "value": "0x1", "data": "0x",
            ]
            switch initialFee {
            case .legacy(let price):
                parameters["gasPrice"] = price.toHexString(withPrefix: true)
            case .eip1559(let priority, let maximum):
                parameters["maxPriorityFeePerGas"] = priority.toHexString(withPrefix: true)
                parameters["maxFeePerGas"] = maximum.toHexString(withPrefix: true)
            }
            let fixture = try ApprovedExecutionTestFixture()
            try fixture.establishGrant(account, network: network.network)
            let snapshot = try fixture.enqueue(
                id: 1, name: "signTransaction", provider: .ethereum,
                body: ["address": account.normalizedAddress, "chainId": "0xa", "object": parameters]
            )
            let action = SendTransactionAction(
                transaction: original, resolvedNetwork: network, walletId: account.walletID, account: account.account
            )
            let decision = try XCTUnwrap(preflightedTransactionForTesting(
                final, reviewedNetwork: network, approvedAccount: account
            ))
            let permit = try fixture.authorize(
                snapshot: snapshot, action: .approveTransaction(action), decision: .transaction(decision)
            )
            XCTAssertTrue(permit.consumeExecution())
            let expected = try EthereumSigner.signedTransaction(
                transaction: decision, privateKey: XCTUnwrap(WalletPrivateKey(data: Vectors.ethereumSignerPrivateKey)),
                network: network
            ).get()
            final.nonce = "0x8"
            let signerPreparation = makeWalletSigningPreparationForTesting(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
                isCurrent: { true },
                sign: { operation, source in await access.sign(operation, validating: source) },
                retireSigningMaterial: { access.invalidate() },
                commit: .native
            )
            let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
            guard case .success(.broadcast(let output)) = await signer.sign(),
                  case .ethereum(let signed, let hash, _) = output.transaction else {
                return XCTFail("Expected signed Ethereum transaction")
            }
            XCTAssertEqual(signed, expected)
            XCTAssertEqual(hash, EthereumSigner.transactionHash(signedTransaction: expected))
            assertUnavailable(await signer.sign())
            if finalFee.isEIP1559 { XCTAssertTrue(signed.hasPrefix("0x02")) }
        }
    }

    func testSolanaMessageTransactionAndBatchSignaturesPreserveOrder() async throws {
        let publicKeyData = try XCTUnwrap(WalletCrypto.base58Decode(string: Vectors.solanaPreparedSignerPublicKey))
        let messages = [UInt8(9), UInt8(10)].map { seed in
            SolanaMessageFixture.wireMessage(accountKeys: [publicKeyData], blockhashSeed: seed,
                                            bodyAfterBlockhash: Data.encodeLength(0))
        }
        let prepared = try messages.map {
            try SolanaSigner().preparedTransactionMessageForSigning(
                message: WalletCrypto.base58Encode(data: $0), publicKey: Vectors.solanaPreparedSignerPublicKey
            ).get()
        }
        let cases: [(SignMessageAction.Payload, [Data])] = [
            (.signature(.solanaMessage(walletSigningTestMessage)), [walletSigningTestMessage]),
            (.signature(.solanaTransaction(prepared[0])), [messages[0]]),
            (.signature(.solanaTransactions(prepared)), messages),
        ]
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
        for (payload, expectedMessages) in cases {
            let (account, access) = try unlockedSigningAccess(coin: .solana, key: Vectors.solanaPreparedSignerPrivateKey)
            let permit = try approvedWalletSigningPermitForTesting(approvedAccount: account, payload: payload)
            let signerPreparation = makeWalletSigningPreparationForTesting(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
                isCurrent: { true },
                sign: { operation, source in await access.sign(operation, validating: source) },
                retireSigningMaterial: { access.invalidate() },
                commit: .native
            )
            let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
            let signatures: [String]
            let value = try walletSigningResponseForTesting(await signer.sign().get(), permit: permit).json(messages: .testingEnglish)["result"]
            if let single = value as? String { signatures = [single] }
            else { signatures = try XCTUnwrap(value as? [String]) }
            XCTAssertEqual(signatures.count, expectedMessages.count)
            for (signature, message) in zip(signatures, expectedMessages) {
                let bytes = try XCTUnwrap(WalletCrypto.base58Decode(string: signature))
                XCTAssertTrue(publicKey.isValidSignature(bytes, for: message))
            }
            assertUnavailable(await signer.sign())
        }
    }

    func testMalformedSolanaBatchCannotProducePartialApproval() async throws {
        let account = WalletAccountDescriptor(walletID: walletID, account: solanaAccount())
        let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: account.normalizedAddress))
        let message = WalletCrypto.base58Encode(data: SolanaMessageFixture.wireMessage(
            accountKeys: [publicKey], bodyAfterBlockhash: Data.encodeLength(0)
        ))
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: try WalletAccountCatalog(accounts: [account]).canonicalData()),
            orderedAccounts: [account.specificAccount]
        )
        for messages in [[message, "0"], ["0", message]] {
            var request = try XCTUnwrap(SafariRequest(json: [
                "id": 2, "name": "signAllTransactions", "provider": "solana",
                "host": "wallet.example", "configurationKey": "https://wallet.example",
                "enqueueAttempt": String(repeating: "a", count: 32),
                "admissionDeadline": Int(Date().addingTimeInterval(120).timeIntervalSince1970 * 1_000),
                "workflowVersion": ExtensionBridge.workflowVersion,
                "body": ["publicKey": account.normalizedAddress, "object": ["params": ["messages": messages]]],
            ]))
            request.authorizedAccount = account
            let binding = try requestBindingForTesting(request)
            guard case .immediate(let resolution) = await requestProcessorForTesting().prepare(binding, catalog: catalog) else {
                return XCTFail("A malformed batch must not issue a partial signing approval")
            }
            let response = try XCTUnwrap(resolution.response(for: request))
            XCTAssertNotNil(response.json(messages: .testingEnglish)["error"])
            XCTAssertNil(response.json(messages: .testingEnglish)["result"])
        }
    }

    func testSolanaBroadcastPreservesCosignersAndSignaturePlacement() async throws {
        let signerPublicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: Vectors.solanaPreparedSignerPublicKey))
        let cosigner = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 5, count: 32))
        let singleMessage = SolanaMessageFixture.wireMessage(accountKeys: [signerPublicKey], bodyAfterBlockhash: Data.encodeLength(0))
        let multiMessage = SolanaMessageFixture.wireMessage(
            requiredSignatures: 2, accountKeys: [cosigner.publicKey.rawRepresentation, signerPublicKey],
            bodyAfterBlockhash: Data.encodeLength(0)
        )
        let cosignerSignature = try cosigner.signature(for: multiMessage)
        let serialized = Data([2]) + cosignerSignature + Data(repeating: 0, count: 64) + multiMessage
        let legacy = try SolanaSigner().preparedLegacySignAndSendTransaction(
            message: WalletCrypto.base58Encode(data: singleMessage), publicKey: Vectors.solanaPreparedSignerPublicKey
        ).get()
        let prepared = try SolanaSigner().preparedSerializedTransactionForSignAndSend(
            serializedTransaction: WalletCrypto.base58Encode(data: serialized), publicKey: Vectors.solanaPreparedSignerPublicKey
        ).get()
        let options = try SolanaSigner.preparedSendOptions(from: [
            "maxRetries": 4, "minContextSlot": 42, "preflightCommitment": "confirmed"
        ]).get()
        let cases: [(SignMessageAction.Payload, Data, Int)] = [
            (.solanaLegacyBroadcast(legacy, options), singleMessage, 0),
            (.solanaSerializedBroadcast(prepared, options), multiMessage, 1),
        ]
        for (payload, message, signerIndex) in cases {
            let (account, access) = try unlockedSigningAccess(coin: .solana, key: Vectors.solanaPreparedSignerPrivateKey)
            let permit = try approvedWalletSigningPermitForTesting(
                approvedAccount: account, payload: payload,
                serializedTransaction: signerIndex == 1 ? WalletCrypto.base58Encode(data: serialized) : nil
            )
            let signerPreparation = makeWalletSigningPreparationForTesting(
                scope: try XCTUnwrap(WalletSigningScope(permit: permit)),
                isCurrent: { true },
                sign: { operation, source in await access.sign(operation, validating: source) },
                retireSigningMaterial: { access.invalidate() },
                commit: .native
            )
            let signer = try await boundWalletSigningSessionForTesting(signerPreparation, permit: permit)
            guard case .success(.broadcast(let output)) = await signer.sign(),
                  case .solana(let signed, let signature, _, _, _) = output.transaction else {
                return XCTFail("Expected signed Solana transaction")
            }
            let bytes = try XCTUnwrap(Data(base64Encoded: signed))
            let signatureOffset = 1 + signerIndex * 64
            let signerSignature = bytes.subdata(in: signatureOffset..<(signatureOffset + 64))
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: signerPublicKey)
            XCTAssertTrue(publicKey.isValidSignature(signerSignature, for: message))
            XCTAssertEqual(bytes.suffix(message.count), message)
            if signerIndex == 1 {
                XCTAssertEqual(bytes.subdata(in: 1..<65), cosignerSignature)
                XCTAssertEqual(signature, WalletCrypto.base58Encode(data: cosignerSignature))
            } else {
                XCTAssertEqual(signature, WalletCrypto.base58Encode(data: signerSignature))
            }
            assertUnavailable(await signer.sign())
        }
    }

    private func unlockedSigningAccess(coin: WalletCoin, key: Data) throws -> (WalletAccountDescriptor, UnlockedAccountSigner) {
        let password = Data("signing-tests".utf8)
        let storedKey = try XCTUnwrap(WalletStoredKey.importPrivateKey(privateKey: key, name: "Signer", password: password, coin: coin))
        let wallet = WalletContainer(id: walletID, key: storedKey)
        let account = try XCTUnwrap(wallet.accounts.first)
        let descriptor = WalletAccountDescriptor(walletID: walletID, account: account)
        let access = try XCTUnwrap(UnlockedAccountSigner(
            approvedAccount: descriptor,
            taking: wallet.privateKey(passwordData: password, account: account)
        ))
        return (descriptor, access)
    }

    private func descriptor(
        address: String = Vectors.sequentialEthereumAddress,
        path: String = "m/44'/60'/0'/0/0"
    ) -> WalletAccountDescriptor {
        WalletAccountDescriptor(walletID: walletID, coin: .ethereum, normalizedAddress: address.lowercased(), derivationPath: path)
    }

    private func solanaAccount() -> WalletAccount {
        WalletAccount(address: Vectors.sequentialSolanaAddress, coin: .solana, derivation: .solanaSolana,
                      derivationPath: "m/44'/501'/0'/0'", publicKey: Vectors.sequentialSolanaPublicKey, extendedPublicKey: "")
    }

    private func requestAccess(
        approved: WalletAccountDescriptor,
        backing: SigningProbe,
        deadline: Date = .distantFuture,
        isCurrent: @escaping @Sendable () -> Bool = { true },
        clock: @escaping @MainActor @Sendable () -> Date = Date.init
    ) -> WalletSigningPreparation {
        makeWalletSigningPreparationForTesting(
            scope: walletSigningScopeForTesting(approvedAccount: approved, deadline: deadline),
            isCurrent: isCurrent,
            sign: { operation, _ in await backing.sign(operation) },
            retireSigningMaterial: { backing.retireSigningMaterial() },
            commit: .vault(acquire: { WalletExecutionLease {} }),
            clock: clock
        )
    }

    private func assertUnavailable(
        _ result: Result<WalletSigningOutput, WalletSigningFailure>,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .failure(.authorizationUnavailable) = result else {
            return XCTFail("Expected unavailable signing authorization", file: file, line: line)
        }
    }

    @MainActor
    private final class SigningProbe {
        private nonisolated let invalidationCount = Mutex(0)
        var operations = [ApprovedWalletSigningOperation]()
        nonisolated var retirements: Int { invalidationCount.withLock { $0 } }
        var failure: WalletSigningFailure?
        var beforeReturn: (@MainActor () async -> Void)?

        @MainActor
        func sign(_ operation: ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> {
            operations.append(operation)
            let result = failure.map { Result<WalletSigningOutput, WalletSigningFailure>.failure($0) } ?? walletSigningResultForTesting(operation)
            await beforeReturn?()
            return result
        }

        nonisolated func retireSigningMaterial() { invalidationCount.withLock { $0 += 1 } }
    }
}

#if os(iOS) || os(visionOS)
private final class WalletRemovalFixtureVaultKeys: SafariApprovalKeyStoring, SafariApprovalIntegrityKeyStoring, Sendable {
    private let onRemove: @Sendable () -> Void

    init(onRemove: @escaping @Sendable () -> Void) { self.onRemove = onRemove }

    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws {
        XCTFail("Source mutation fixture must not publish keys")
        throw SafariApprovalVault.Error.unavailable
    }
    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes {
        XCTFail("Source mutation fixture must not read keys")
        throw SafariApprovalVault.Error.unavailable
    }
    func availability(identities: [SafariApprovalKeyIdentity]) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] {
        Dictionary(uniqueKeysWithValues: identities.map { ($0, .missing) })
    }
    func removeAll() throws { onRemove() }
    func loadOrCreate() throws -> SecretBytes {
        XCTFail("Source mutation fixture must not create integrity keys")
        throw SafariApprovalVault.Error.unavailable
    }
}
#endif

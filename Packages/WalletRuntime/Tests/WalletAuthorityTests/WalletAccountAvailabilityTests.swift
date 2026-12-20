import Foundation
import Security
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class WalletAccountAvailabilityTests: XCTestCase {
    func testObservedReplacementPermanentlyRetiresAnExportBeforeReload() async throws {
        let reader = KeychainCopyMatchingStub()
        let original = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": original]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let keychain = Keychain(copyMatching: reader.copyMatching)
        let manager = WalletsManager(keychain: keychain)
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID,
            credentialIdentity: .init(status: { .current })))
        let secret = try await manager.exportPrivateKey(wallet: wallet, account: account, authorization: grant)
        defer { secret.invalidate() }
        XCTAssertTrue(secret.withText { _ in })

        reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        let acquire = WalletAccountAvailability.keychain(keychain, observing: manager.repository.validity)
        let lease = try XCTUnwrap(try acquire([WalletAccountDescriptor(walletID: wallet.id, account: account)]))
        defer { lease.release() }
        XCTAssertFalse(lease.isValid)
        XCTAssertTrue(secret.isInvalidated)
        XCTAssertFalse(secret.withText { _ in })

        reader.walletData[wallet.id] = original
        await assertWalletReload(manager)
        XCTAssertTrue(secret.isInvalidated)
        XCTAssertFalse(secret.withText { _ in })
    }

    func testReloadReplacesARevokedRecordVersionAfterSourceRestoration() async throws {
        let reader = KeychainCopyMatchingStub()
        let original = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        reader.attributes = [reader.walletAttributes(id: "a"), reader.walletAttributes(id: "z")]
        reader.walletData = ["a": original, "z": original]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let scans = Mutex(0)
        let pause = Mutex(false)
        let entered = expectation(description: "Reload captured the old record version")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let keychain = Keychain(copyMatching: { query, output in
            let status = reader.copyMatching(query, output)
            let attributes = query as NSDictionary
            if attributes[kSecReturnAttributes as String] as? Bool == true { scans.withLock { $0 += 1 } }
            if attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.z",
               pause.withLock({ armed in defer { armed = false }; return armed }) {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            return status
        })
        let manager = WalletsManager(keychain: keychain)
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "a"))
        scans.withLock { $0 = 0 }
        pause.withLock { $0 = true }
        let reload = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 5)

        reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        _ = try keychain.checkedRecord(walletID: wallet.id, expectedDigest: nil, observing: manager.repository.validity)
        reader.walletData[wallet.id] = original
        _ = try keychain.checkedRecord(walletID: wallet.id, expectedDigest: nil, observing: manager.repository.validity)
        release.signal()

        let loaded = await reload.value
        XCTAssertTrue(loaded)
        XCTAssertEqual(scans.withLock { $0 }, 2)
        XCTAssertTrue(try XCTUnwrap(manager.currentWallet(id: wallet.id)).hasSameAccountSource(as: wallet))
        let account = try XCTUnwrap(wallet.accounts.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
        XCTAssertTrue(challenge.isPending(for: manager.authorityID))
    }

    func testLateAvailabilityAndSigningChecksPreserveTheNewExportAndPublishedCatalog() async throws {
        try await assertLateSourceChecks(reloadFails: false)
    }

    func testLateRemovalDisablesTheCachedAccountAfterAnUnavailableReload() async throws {
        try await assertLateSourceChecks(reloadFails: true)
    }

    func testAvailabilityRemovalSurvivesCredentialInvalidationForAnotherWallet() async throws {
        let reader = KeychainCopyMatchingStub()
        let data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        reader.attributes = [reader.walletAttributes(id: "removed"), reader.walletAttributes(id: "other")]
        reader.walletData = ["removed": data, "other": data]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let removed = try XCTUnwrap(manager.currentWallet(id: "removed"))
        let account = try XCTUnwrap(removed.accounts.first)
        let other = try XCTUnwrap(manager.currentWallet(id: "other"))
        let validity = manager.repository.validity
        let backup = try validity.token(forExporting: other)
        let keychain = Keychain(copyMatching: { query, result in
            let status = reader.copyMatching(query, result)
            backup.credentialDidChange()
            return status
        })
        let acquire = WalletAccountAvailability.keychain(keychain, observing: validity)
        let lease = try XCTUnwrap(try acquire([WalletAccountDescriptor(walletID: removed.id, account: account)]))
        defer { lease.release() }
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: removed))
        XCTAssertNotNil(manager.reviewCatalog())

        reader.walletData[removed.id] = nil
        reader.attributes = [reader.walletAttributes(id: other.id)]
        XCTAssertFalse(lease.isValid)
        XCTAssertFalse(backup.isCurrent)
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: removed))
        XCTAssertNil(manager.reviewCatalog())
        await expectEventually { manager.wallets.map(\.id) == [other.id] && manager.reviewCatalog() != nil }
    }

    private func makeRecoveryFixture(gate: WalletSigningSourceCheckGate? = nil) async throws
        -> (KeychainCopyMatchingStub, WalletsManager, WalletSnapshot) {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet"), reader.walletAttributes(id: "broken")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture, "broken": Data()]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            let status = reader.copyMatching(query, result)
            if let gate, (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet" {
                XCTAssertTrue(gate.check())
            }
            return status
        }))
        await assertWalletReload(manager, succeeds: false)
        return (reader, manager, try XCTUnwrap(manager.walletsForDisplay.first))
    }

    func testRemovalCanPruneAnUnchangedRecoveryRecordAfterRetry() async throws {
        let (reader, manager, wallet) = try await makeRecoveryFixture()
        let record = manager.repository.validity.beginRecordRead(wallet.id)
        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(manager.canExport(wallet))

        reader.walletData[wallet.id] = nil
        record.confirm(.missing, refresh: .automatic)

        XCTAssertFalse(manager.canExport(wallet))
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)
    }

    func testLateRemovalCannotPruneARestoredRecoveryWalletWithIdenticalBytes() async throws {
        try await assertLateRemovalAfterRestoration()
    }

    func testLateRemovalCannotInterruptBackupDuringAnotherRecoveryRetry() async throws {
        try await assertLateRemovalAfterRestoration(pausingAt: expectation(description: "Retry captured the restored wallet"))
    }

    private func assertLateRemovalAfterRestoration(pausingAt captured: XCTestExpectation? = nil) async throws {
        let gate = captured.map { WalletSigningSourceCheckGate(started: $0) }
        defer { gate?.release() }
        let (reader, manager, wallet) = try await makeRecoveryFixture(gate: gate)
        let validity = manager.repository.validity
        let earlier = validity.beginRecordRead(wallet.id)
        let original = try XCTUnwrap(reader.walletData.removeValue(forKey: wallet.id))
        reader.attributes = [reader.walletAttributes(id: "broken")]
        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)

        reader.walletData[wallet.id] = original
        reader.attributes.append(reader.walletAttributes(id: wallet.id))
        await assertWalletReload(manager, succeeds: false)
        let restored = try XCTUnwrap(manager.walletsForDisplay.first)
        let backup = try validity.token(forExporting: restored)

        if let gate, let captured {
            gate.arm(check: 1)
            let retry = Task { await manager.reloadFromStore() }
            await fulfillment(of: [captured], timeout: 3)
            earlier.confirm(.missing, refresh: .automatic)
            gate.release()
            let loaded = await retry.value
            XCTAssertFalse(loaded)
        } else {
            earlier.confirm(.missing, refresh: .automatic)
        }

        XCTAssertTrue(manager.canExport(restored))
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(restored.accounts.first), wallet: restored))
        XCTAssertTrue(backup.isCurrent)
    }

    private func assertLateSourceChecks(reloadFails: Bool) async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        for signing in [false, true] {
            let reader = KeychainCopyMatchingStub()
            let original = Vectors.ownedMnemonicWalletJSON
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData["wallet"] = original
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let captured = expectation(description: "Source check captured the wallet read result")
            let gate = WalletSigningSourceCheckGate(started: captured)
            defer { gate.release() }
            let scans = LockedTestValue(0)
            let keychain = Keychain(copyMatching: { query, output in
                let status = reader.copyMatching(query, output)
                let attributes = query as NSDictionary
                if attributes[kSecReturnAttributes as String] as? Bool == true { scans.increment() }
                if attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet" {
                    XCTAssertTrue(gate.check())
                }
                return status
            })
            let manager = WalletsManager(keychain: keychain)
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            let repository = manager.repository
            let source = WalletRepository.Source(walletID: wallet.id, data: original, password: Vectors.walletCoreJSONMnemonicPassword)
            defer { source.invalidate() }
            let acquire = WalletAccountAvailability.keychain(keychain, observing: repository.validity)
            let lease = try XCTUnwrap(try acquire([WalletAccountDescriptor(walletID: wallet.id, account: account)]))
            defer { lease.release() }

            if reloadFails { reader.walletData[wallet.id] = nil }
            gate.arm(check: 1)
            let pending = Task.detached { signing ? try repository.sourceIsCurrent(source.identity) : lease.isValid }
            await fulfillment(of: [captured], timeout: 3)
            if reloadFails {
                reader.attributesStatus = errSecIO
                await assertWalletReload(manager, succeeds: false)
                XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
                gate.release()
                let valid = try await pending.value
                XCTAssertFalse(valid)
                XCTAssertEqual(manager.loadState, .failed(.unavailable))
                XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
                continue
            }

            reader.walletData[wallet.id] = original + Data([32])
            await assertWalletReload(manager)
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
            let fresh = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            defer { fresh.invalidate() }
            gate.release()
            _ = try await pending.value

            XCTAssertTrue(fresh.withText { _ in })
            let current = try await manager.validateCurrentExport(fresh)
            XCTAssertTrue(current)
            XCTAssertNotNil(manager.reviewCatalog())
            XCTAssertEqual(scans.value, 2)
        }
    }

    func testAvailabilityAndSigningChecksFenceRemovedWalletUntilItIsPublished() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        for (signing, unavailable) in [(true, true), (true, false), (false, true), (false, false)] {
            let reader = KeychainCopyMatchingStub()
            let data = Vectors.walletCoreJSONPrivateKeyFixture
            reader.walletData["wallet"] = data
            reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            let keychain = Keychain(copyMatching: reader.copyMatching)
            let manager = WalletsManager(keychain: keychain)
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            if unavailable {
                reader.attributesStatus = errSecIO
                await assertWalletReload(manager, succeeds: false)
            }
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            let reads = reader.passwordReadCount
            reader.walletData = [:]
            reader.attributes = []
            if signing {
                let source = WalletRepository.Source(walletID: wallet.id, data: data, password: Vectors.walletCoreJSONPrivateKeyPassword)
                defer { source.invalidate() }
                XCTAssertFalse(try manager.repository.sourceIsCurrent(source.identity))
            } else {
                let acquire = WalletAccountAvailability.keychain(keychain, observing: manager.repository.validity)
                let lease = try XCTUnwrap(try acquire([WalletAccountDescriptor(walletID: wallet.id, account: account)]))
                defer { lease.release() }
                XCTAssertFalse(lease.isValid)
            }
            XCTAssertEqual(reader.passwordReadCount, reads)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            if unavailable {
                XCTAssertEqual(manager.loadState, .failed(.unavailable))
                reader.attributesStatus = errSecSuccess
                await assertWalletReload(manager)
            }
            await expectEventually { manager.wallets.isEmpty && manager.reviewCatalog() != nil }
        }
    }

    func testAvailabilityObservationDuringRetrySupersedesOnlyContradictedReads() async throws {
        for failure in [WalletsManager.LoadFailure.unavailable, .corrupt] {
            try await assertReload(.unchanged, after: failure)
            try await assertReload(.removed, after: failure)
        }
    }

    func testSuccessfulSourceChecksSupersedeAnOlderReplacement() async throws {
        try await assertReload(.restoredBeforeAvailability)
        try await assertReload(.restoredBeforeSigning)
    }

    func testRemovalDuringColdStartRetryCannotPublishTheTransientWallet() async throws {
        try await assertReload(.removed, after: .unavailable, coldStart: true)
    }

    func testRemovalDuringColdStartRetryCannotEnterRecovery() async throws {
        try await assertReload(.removed, after: .unavailable, coldStart: true, corruptSibling: true)
    }

    func testRemovalDuringRetryPreservesOtherRecoveryWallets() async throws {
        try await assertReload(.removed, after: .unavailable, corruptSibling: true)
    }

    private enum Observation { case unchanged, removed, restoredBeforeAvailability, restoredBeforeSigning }

    private func assertReload(_ observation: Observation, after failure: WalletsManager.LoadFailure? = nil,
                              coldStart: Bool = false, corruptSibling: Bool = false) async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let scenario = "\(observation), previous failure = \(String(describing: failure)), coldStart = \(coldStart)"
        let removed = observation == .removed
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData["wallet"] = Vectors.walletCoreJSONPrivateKeyFixture
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let scans = LockedTestValue(0)
        let hold = Mutex(false)
        let captured = expectation(description: "Inventory captured the wallet before the source check")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let keychain = Keychain(copyMatching: { query, result in
            let status = reader.copyMatching(query, result)
            let attributes = query as NSDictionary
            if attributes[kSecReturnAttributes as String] as? Bool == true { scans.increment() }
            if attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
               hold.withLock({ value in defer { value = false }; return value }) {
                captured.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            return status
        })
        var publishedIDs = [[String]]()
        weak var observed: WalletsManager?
        let manager = WalletsManager(keychain: keychain, publishLocalChange: {
            publishedIDs.append(observed?.wallets.map(\.id) ?? [])
        })
        observed = manager
        let wallet: WalletSnapshot
        if coldStart {
            wallet = WalletSnapshot(try XCTUnwrap(WalletContainer(validating: "wallet", data: Vectors.walletCoreJSONPrivateKeyFixture)))
        } else {
            await assertWalletReload(manager)
            wallet = try XCTUnwrap(manager.wallets.first)
        }
        let account = try XCTUnwrap(wallet.accounts.first)
        let acquire = WalletAccountAvailability.keychain(keychain, observing: manager.repository.validity)
        let lease = try XCTUnwrap(try acquire([WalletAccountDescriptor(walletID: wallet.id, account: account)]))
        defer { lease.release() }
        if let failure {
            switch failure {
            case .unavailable: reader.attributesStatus = errSecIO
            case .corrupt:
                reader.attributes.append(reader.walletAttributes(id: "broken"))
                reader.walletData["broken"] = Data()
            }
            await assertWalletReload(manager, succeeds: false)
            XCTAssertEqual(manager.loadState, .failed(failure))
            XCTAssertEqual(manager.hasLoadedSnapshot, !coldStart)
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !coldStart)
            reader.attributesStatus = errSecSuccess
            reader.attributes = [reader.walletAttributes(id: wallet.id)]
            reader.walletData["broken"] = nil
        } else {
            reader.walletData[wallet.id] = Vectors.ownedMnemonicWalletJSON
        }
        if corruptSibling {
            reader.attributes.append(reader.walletAttributes(id: "broken"))
            reader.walletData["broken"] = Data()
            reader.attributes.append(reader.walletAttributes(id: "other"))
            reader.walletData["other"] = Vectors.walletCoreJSONPrivateKeyFixture
        }
        scans.value = 0
        hold.withLock { $0 = true }
        let retry = Task { await manager.reloadFromStore() }
        await fulfillment(of: [captured], timeout: 3)
        switch observation {
        case .removed:
            reader.walletData[wallet.id] = nil
            reader.attributes = reader.walletData.keys.map { reader.walletAttributes(id: $0) }
        case .restoredBeforeSigning, .restoredBeforeAvailability:
            reader.walletData[wallet.id] = Vectors.walletCoreJSONPrivateKeyFixture
        case .unchanged: break
        }
        if observation == .restoredBeforeSigning {
            let source = WalletRepository.Source(walletID: wallet.id, data: Vectors.walletCoreJSONPrivateKeyFixture,
                                                 password: Vectors.walletCoreJSONPrivateKeyPassword)
            defer { source.invalidate() }
            XCTAssertTrue(try manager.repository.sourceIsCurrent(source.identity))
        } else {
            XCTAssertEqual(lease.isValid, !removed, scenario)
        }
        XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !removed && !coldStart, scenario)
        release.signal()

        let loaded = await retry.value
        if corruptSibling {
            XCTAssertFalse(loaded)
            XCTAssertEqual(manager.loadState, .failed(.corrupt))
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["other"], scenario)
            let other = try XCTUnwrap(manager.walletsForDisplay.first)
            XCTAssertTrue(manager.canExport(other), scenario)
            XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(other.accounts.first), wallet: other), scenario)
            XCTAssertFalse(manager.canExport(wallet))
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            return
        }
        XCTAssertTrue(loaded, scenario)
        XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !removed, scenario)
        XCTAssertEqual(manager.wallets.map(\.id), removed ? [] : [wallet.id], scenario)
        XCTAssertNotNil(manager.reviewCatalog(), scenario)
        if coldStart { XCTAssertFalse(publishedIDs.contains([wallet.id])) }
        if !removed {
            XCTAssertTrue(try XCTUnwrap(manager.currentWallet(id: wallet.id)).hasSameAccountSource(as: wallet), scenario)
        }
        XCTAssertEqual(scans.value, observation == .unchanged ? 1 : 2, scenario)
    }

    func testNativeAvailabilityUsesCurrentSelectedWalletWithoutReadingPassword() throws {
        let data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        let wallet = try XCTUnwrap(WalletContainer(validating: "wallet", data: data))
        let account = try XCTUnwrap(wallet.accounts.first)
        let descriptor = WalletAccountDescriptor(walletID: wallet.id, account: account)
        let reader = KeychainCopyMatchingStub()
        reader.walletData = [wallet.id: data, "unrelated": Data("corrupt".utf8)]
        let acquire = WalletAccountAvailability.keychain(Keychain(copyMatching: reader.copyMatching))
        let lease = try XCTUnwrap(try acquire([descriptor]))
        defer { lease.release() }
        XCTAssertTrue(lease.isValid)
        reader.walletReadStatuses = [wallet.id: errSecIO]
        XCTAssertFalse(lease.isValid)
        reader.walletReadStatuses = [:]
        XCTAssertTrue(lease.isValid)
        reader.walletData[wallet.id] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        XCTAssertFalse(lease.isValid)
        reader.walletData.removeValue(forKey: wallet.id)
        XCTAssertFalse(lease.isValid)
        XCTAssertEqual(reader.passwordReadCount, 0)
    }

    func testUnboundSourceFailsClosedAndReleasedValidationCannotBeReused() throws {
        let source = WalletAccountAvailability()
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        XCTAssertNil(try source.acquire([account]))
        let releases = Mutex(0)
        source.bind { accounts in
            WalletAccountAvailabilityLease(validate: { accounts == [account] },
                                           release: { releases.withLock { $0 += 1 } })
        }
        let lease = try XCTUnwrap(try source.acquire([account]))
        XCTAssertTrue(lease.isValid)
        lease.release()
        lease.release()
        XCTAssertFalse(lease.isValid)
        XCTAssertEqual(releases.withLock { $0 }, 1)
    }

    func testCancellationDuringAvailabilityReadRejectsLateValidation() async {
        let entered = expectation(description: "Availability read started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let lease = WalletAccountAvailabilityLease(validate: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return true
        })
        let pending = Task.detached { lease.isValid }
        await fulfillment(of: [entered], timeout: 2)
        pending.cancel()
        release.signal()
        let valid = await pending.value
        XCTAssertFalse(valid)
        lease.release()
    }

    func testCancellationInsideGrantValidationCannotPersistPermission() async throws {
        let fixture = try ApprovedExecutionTestFixture(accountAvailability: { _ in
            WalletAccountAvailabilityLease(validate: {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            })
        })
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        let permit = try fixture.authorize(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                                        initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount])
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        let store = fixture.store
        let result = await Task.detached {
            store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion)
        }.value
        XCTAssertEqual(result, .ownershipLost)
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged authority") }
        XCTAssertNil(authority.ethereumAccount)
    }

    func testGrantRechecksTheReviewedRouteAfterContentionAndHoldsItThroughCommit() async throws {
        let reviewed = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let changed = EthereumNetwork(chainId: reviewed.chainId, name: reviewed.name, symbol: reviewed.symbol,
            nativeCurrencyDecimals: reviewed.nativeCurrencyDecimals, rpcEndpoint: .unauthenticated(
                try XCTUnwrap(URL(string: "https://replacement.example/"))),
            isTestnet: false, mightShowPrice: false, explorer: nil)
        for replace in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("network.lock")
            let writer = AuthorityFileLock(fileURL: url)
            let reader = AuthorityFileLock(fileURL: url)
            let route = LockedTestValue(reviewed)
            let checks = LockedTestValue(0)
            let releases = LockedTestValue(0)
            let fixture = try ApprovedExecutionTestFixture(accountAvailability: { _ in
                WalletAccountAvailabilityLease(validate: {
                    checks.increment()
                    XCTAssertEqual(try? writer.tryAcquire(), false)
                    return true
                }, release: { releases.increment() })
            }, networkAvailability: { selected throws(WalletAccountAvailability.AcquisitionError) in
                try WalletAccountAvailability.acquireNetwork(selected, lock: reader) { route.value }
            })
            let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
                normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
            let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
            let permit = try fixture.authorize(snapshot: snapshot,
                action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                    initiallyConnectedProviders: [], network: reviewed)),
                decision: .accountSelection(.init(accounts: [account], ethereumNetwork: reviewed)),
                accounts: [account.specificAccount])
            XCTAssertTrue(permit.consumeExecution())
            let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
            XCTAssertTrue(try writer.tryAcquire())
            guard case .retry = fixture.store.attemptCompletion(permit: permit, result: completion) else {
                return XCTFail("A contended grant must retry before changing permissions")
            }
            XCTAssertEqual(releases.value, 1)
            if replace { route.value = changed }
            writer.release()
            let bridge = ExtensionBridge(store: fixture.store)
            let completed = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(completed, .persisted)
            XCTAssertEqual(releases.value, 2)
            XCTAssertEqual(checks.value, replace ? 0 : 1)
            XCTAssertTrue(try writer.tryAcquire())
            writer.release()
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected current authority") }
            XCTAssertEqual(authority.ethereumAccount, replace ? nil : account)
        }
    }

    func testBlockedAvailabilityPreparationKeepsBridgeResponsiveAndHonorsRevocation() async throws {
        for switching in [false, true] {
            let gate = AvailabilityPreparationGate(entered: expectation(description: "Availability preparation started"))
            defer { gate.release.signal() }
            let fixture = try completionFixture(switching: switching, accountAvailability: gate.acquire)
            gate.isBlocking.value = true
            let pending = Task { await fixture.complete() }
            defer { pending.cancel() }
            await fulfillment(of: [gate.entered], timeout: 2)

            let progressed = expectation(description: "Bridge reads and revocation finished during preparation")
            let didProgress = LockedTestValue(false)
            let progress = Task {
                defer { progressed.fulfill() }
                guard case .snapshot = await fixture.bridge.configurationSnapshot(
                    configurationKey: "https://unrelated.example", profileIdentifier: nil
                ), case .found = await fixture.bridge.load(handle: fixture.handle),
                      case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                        configurationKey: fixture.configurationKey, profileIdentifier: nil
                      ), case .revoked = await fixture.bridge.revoke(
                        configurationKey: fixture.configurationKey, provider: .ethereum,
                        attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                        expected: authority.version, profileIdentifier: nil
                      ) else { return XCTFail("Expected bridge progress while availability preparation is blocked") }
                didProgress.value = true
            }
            await fulfillment(of: [progressed], timeout: 2)
            XCTAssertTrue(didProgress.value)
            XCTAssertEqual(gate.leaseReleases.value, 0)
            gate.release.signal()
            await progress.value
            let result = await pending.value
            XCTAssertEqual(result, switching ? .ownershipLost : .persisted)
            XCTAssertEqual(gate.leaseReleases.value, 1)
            XCTAssertEqual(gate.leaseValidations.value, 0)
            guard case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                configurationKey: fixture.configurationKey, profileIdentifier: nil
            ), case .response(let delivery) = await fixture.bridge.prepareResponseDelivery(
                id: fixture.handle.id, configurationKey: fixture.configurationKey,
                requestToken: fixture.handle.requestToken, profileIdentifier: nil, access: .worker
            ), let response = delivery.json["response"] as? [String: Any],
                  let error = response["error"] as? [String: Any] else {
                return XCTFail("Expected the revocation response")
            }
            XCTAssertNil(authority.ethereumAccount)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
            XCTAssertEqual(error["code"] as? Int, 4100)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
        }
    }

    func testCancellationDuringAvailabilityPreparationReleasesLateLeaseWithoutGranting() async throws {
        for switching in [false, true] {
            let gate = AvailabilityPreparationGate(entered: expectation(description: "Cancellable availability preparation started"))
            defer { gate.release.signal() }
            let fixture = try completionFixture(switching: switching, accountAvailability: gate.acquire)
            gate.isBlocking.value = true
            let pending = Task { await fixture.complete() }
            defer { pending.cancel() }
            await fulfillment(of: [gate.entered], timeout: 2)
            pending.cancel()
            gate.release.signal()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            XCTAssertEqual(gate.leaseReleases.value, 1)
            XCTAssertEqual(gate.leaseValidations.value, 0)
            guard case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                configurationKey: fixture.configurationKey, profileIdentifier: nil
            ), case .pending = await fixture.bridge.prepareResponseDelivery(
                id: fixture.handle.id, configurationKey: fixture.configurationKey,
                requestToken: fixture.handle.requestToken, profileIdentifier: nil, access: .worker
            ) else { return XCTFail("Canceled preparation must leave the request uncommitted") }
            XCTAssertEqual(authority.ethereumAccount, switching ? fixture.account : nil)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    private struct CompletionFixture {
        let bridge: ExtensionBridge
        let handle: RequestHandle
        let configurationKey: String
        let account: WalletAccountDescriptor
        let complete: @Sendable () async -> ExtensionBridge.StoreMutationResult
    }

    private func completionFixture(
        switching: Bool,
        accountAvailability: @escaping WalletAccountAvailability.Acquire
    ) throws -> CompletionFixture {
        let fixture = try ApprovedExecutionTestFixture(accountAvailability: accountAvailability)
        let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x" + String(repeating: "1", count: 40), derivationPath: "m/44'/60'/0'/0/0")
        let bridge = ExtensionBridge(store: fixture.store)
        if switching {
            try fixture.establishGrant(account)
            let snapshot = try fixture.enqueue(id: 1, name: "switchEthereumChain", provider: .ethereum,
                body: ["address": account.normalizedAddress, "chainId": "0x1", "object": ["chainId": "0xa"]])
            return CompletionFixture(bridge: bridge, handle: snapshot.handle,
                configurationKey: snapshot.configurationKey, account: account,
                complete: { await bridge.completeImmediate(handle: snapshot.handle, resolution: .ethereumChain("0xa")) })
        }
        let network = try XCTUnwrap(AuthorityTestNetworks.ethereum)
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        let permit = try fixture.authorize(snapshot: snapshot,
            action: .selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                                        initiallyConnectedProviders: [], network: network)),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: network)),
            accounts: [account.specificAccount])
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        return CompletionFixture(bridge: bridge, handle: snapshot.handle,
            configurationKey: snapshot.configurationKey, account: account,
            complete: { await bridge.complete(permit: permit, result: completion) })
    }
}

private final class AvailabilityPreparationGate: Sendable {
    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    let isBlocking = LockedTestValue(false)
    let leaseReleases = LockedTestValue(0)
    let leaseValidations = LockedTestValue(0)

    init(entered: XCTestExpectation) { self.entered = entered }

    func acquire(_ accounts: Set<WalletAccountDescriptor>) -> WalletAccountAvailabilityLease? {
        guard isBlocking.value else { return WalletAccountAvailabilityLease(validate: { true }) }
        entered.fulfill()
        guard release.wait(timeout: .now() + 5) == .success else {
            XCTFail("Availability preparation was not released")
            return nil
        }
        return WalletAccountAvailabilityLease(validate: { [leaseValidations] in
            leaseValidations.increment()
            return true
        }, release: { [leaseReleases] in leaseReleases.increment() })
    }
}

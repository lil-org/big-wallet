import Foundation
import Security
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority

@MainActor
final class WalletLoadRecoveryTests: XCTestCase {
    func testFailurePublishesStatusWithoutPublishingOrDiscardingCachedWallets() async throws {
        let reader = makeReader()
        var publications = 0
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching),
                                    publishLocalChange: { publications += 1 })
        let states = Mutex([WalletsManager.LoadState]())
        let observer = NotificationCenter.default.addObserver(forName: .walletsLoadStateChanged, object: manager, queue: .main) { _ in
            let state = MainActor.assumeIsolated { manager.loadState }
            states.withLock { $0.append(state) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertEqual(manager.loadState, .idle)
        XCTAssertNil(manager.reviewCatalog())
        await assertWalletReload(manager)
        let original = manager.wallets
        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        await assertWalletReload(manager, succeeds: false)

        XCTAssertEqual(manager.wallets, original)
        XCTAssertEqual(manager.walletsForDisplay, original)
        let wallet = try XCTUnwrap(original.first)
        XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
        XCTAssertTrue(manager.hasLoadedSnapshot)
        XCTAssertFalse(manager.isStoreReady)
        XCTAssertNil(manager.reviewCatalog())
        XCTAssertEqual(publications, 1)
        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)
        XCTAssertNotNil(manager.reviewCatalog())
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(states.withLock { $0 }, [
            .loading, .ready, .failed(.unavailable),
            .loading, .failed(.unavailable), .loading, .ready,
        ])
    }

    func testExternalChangeFencesCachedPublicAccountsUntilASuccessfulReload() async throws {
        for deleted in [false, true] {
            let reader = makeReader()
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
            if deleted {
                reader.attributes = []
                reader.walletData = [:]
            }
            reader.attributesStatus = errSecInteractionNotAllowed

            let refresh = manager.handleExternalWalletStoreChange()
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            await refresh.value

            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertEqual(manager.walletsForDisplay, [wallet])
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            XCTAssertNil(manager.reviewCatalog())

            reader.attributesStatus = errSecSuccess
            await assertWalletReload(manager)
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !deleted)
        }
    }

    func testConfirmedCorruptionHidesCachedAddressesThroughoutRetryAndUnavailability() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Corrupt store retry started")
        let hold = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
               hold.withLock({ value in defer { value = false }; return value }) {
                entered.fulfill()
                release.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let original = manager.wallets
        let data = try XCTUnwrap(reader.walletData["wallet"])
        reader.walletData["wallet"] = Data("invalid".utf8)

        await assertWalletReload(manager, succeeds: false)

        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertEqual(manager.wallets, original)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)
        XCTAssertFalse(manager.offersWalletRecovery)
        XCTAssertFalse(manager.canExportWallets)
        hold.withLock { $0 = true }
        reader.attributesStatus = errSecInteractionNotAllowed
        let retry = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(manager.loadState, .loading)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)
        release.signal()
        let loaded = await retry.value
        XCTAssertFalse(loaded)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData["wallet"] = data
        await assertWalletReload(manager)
        XCTAssertEqual(manager.walletsForDisplay, original)
        XCTAssertTrue(manager.isStoreReady)
    }

    func testCorruptionBeforeReadFailureHidesCachedAccountsUntilInventoryRecovers() async throws {
        for corruptReadStatus in [errSecSuccess, errSecDecode] {
            for unavailableReadStatus in [errSecInteractionNotAllowed, errSecItemNotFound] {
                let reader = makeReader()
                let data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
                let ids = ["a-readable", "b-corrupt", "c-unavailable"]
                reader.attributes = ids.map { reader.walletAttributes(id: $0) }
                reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, data) })
                let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
                await assertWalletReload(manager)
                let original = manager.wallets
                let token = try manager.repository.validity.token()
                XCTAssertEqual(original.map(\.id), ids)

                reader.walletData["b-corrupt"] = Data("invalid".utf8)
                reader.walletReadStatuses = ["b-corrupt": corruptReadStatus, "c-unavailable": unavailableReadStatus]
                await assertWalletReload(manager, succeeds: false)

                XCTAssertEqual(manager.loadState, .failed(.corrupt))
                XCTAssertEqual(manager.wallets, original)
                XCTAssertTrue(manager.walletsForDisplay.isEmpty)
                XCTAssertTrue(manager.repository.validity.snapshot.recoveryWallets.isEmpty)
                XCTAssertFalse(manager.offersWalletRecovery)
                XCTAssertFalse(manager.canExportWallets)
                XCTAssertFalse(token.isCurrent)
                XCTAssertNil(manager.reviewCatalog())
                for wallet in original {
                    XCTAssertFalse(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
                }

                reader.walletReadStatuses["c-unavailable"] = nil
                await assertWalletReload(manager, succeeds: false)

                XCTAssertEqual(manager.loadState, .failed(.corrupt))
                XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["a-readable", "c-unavailable"])
                XCTAssertTrue(manager.offersWalletRecovery)
                XCTAssertTrue(manager.canExportWallets)
                for wallet in original {
                    XCTAssertEqual(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet),
                                   wallet.id != "b-corrupt")
                }

                reader.walletReadStatuses = [:]
                reader.walletData["b-corrupt"] = data
                await assertWalletReload(manager)

                XCTAssertEqual(manager.walletsForDisplay.map(\.id), ids)
                XCTAssertTrue(manager.isStoreReady)
                XCTAssertNotNil(manager.reviewCatalog())
                XCTAssertFalse(token.isCurrent)
                for wallet in original {
                    XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
                }
            }
        }
    }

    func testCorruptionBeforePublicationWithholdsCachedAddressesUntilAFreshSnapshotIsApplied() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let original = manager.wallets
        let data = try XCTUnwrap(reader.walletData["wallet"])
        reader.walletData["wallet"] = Data("invalid".utf8)
        guard case .failed = await manager.repository.load() else { return XCTFail("Corruption was not observed") }
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)

        reader.attributesStatus = errSecInteractionNotAllowed
        guard case .failed = await manager.repository.load() else { return XCTFail("Unavailability was not observed") }
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData["wallet"] = data
        guard case .loaded = await manager.repository.load() else { return XCTFail("The repaired store was not read") }
        XCTAssertEqual(manager.wallets, original)
        XCTAssertTrue(manager.walletsForDisplay.isEmpty)
        XCTAssertNil(manager.reviewCatalog())

        await assertWalletReload(manager)
        XCTAssertEqual(manager.walletsForDisplay, original)
    }

    func testConcurrentReloadsShareAReadAndOneCancelledWaiterDoesNotCancelOthers() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Store read started")
        let joined = expectation(description: "Second caller joined")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = Mutex(0)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true {
                let first = reads.withLock { count in count += 1; return count == 1 }
                if first { entered.fulfill(); release.wait() }
            }
            return reader.copyMatching(query, result)
        }))
        let first = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 2)
        let second = Task {
            joined.fulfill()
            return await manager.reloadFromStore()
        }
        await fulfillment(of: [joined], timeout: 2)
        first.cancel()
        release.signal()
        let firstResult = await first.value
        let secondResult = await second.value

        XCTAssertFalse(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])
    }

    func testCancelledCallerDoesNotSuppressRefreshResultOrObservedFailure() async throws {
        for readFails in [false, true] {
            let reader = makeReader()
            let entered = expectation(description: "Refresh started")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let reads = Mutex(0)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true {
                    let blocked = reads.withLock { count in count += 1; return count == 2 }
                    if blocked { entered.fulfill(); release.wait() }
                }
                return reader.copyMatching(query, result)
            }))
            await assertWalletReload(manager)
            let refresh = Task { await manager.reloadFromStore() }
            await fulfillment(of: [entered], timeout: 2)
            reader.attributesStatus = readFails ? errSecInteractionNotAllowed : errSecSuccess
            if !readFails { reader.attributes = [] }
            refresh.cancel()
            release.signal()
            let cancelled = await refresh.value

            XCTAssertFalse(cancelled)
            XCTAssertEqual(manager.loadState, readFails ? .failed(.unavailable) : .ready)
            XCTAssertEqual(manager.wallets.map(\.id), readFails ? ["wallet"] : [])
            reader.attributesStatus = errSecSuccess
            reader.attributes = []
            await assertWalletReload(manager)
            XCTAssertTrue(manager.wallets.isEmpty)
            XCTAssertTrue(manager.hasLoadedSnapshot)
            XCTAssertTrue(manager.isStoreReady)
        }
    }

    func testCancellingAllCallersKeepsTheSharedReadAvailableToANewCaller() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Shared enumeration started")
        let joined = expectation(description: "Second caller joined")
        let replacementRequested = expectation(description: "New caller joined the reload")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = Mutex((enumerations: 0, wallets: 0))
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            let fields = query as NSDictionary
            if fields[kSecReturnAttributes as String] as? Bool == true {
                let first = reads.withLock { $0.enumerations += 1; return $0.enumerations == 1 }
                if first { entered.fulfill(); release.wait() }
            }
            if fields[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet" {
                reads.withLock { $0.wallets += 1 }
            }
            return reader.copyMatching(query, result)
        }))
        let first = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 3)
        let second = Task {
            joined.fulfill()
            return await manager.reloadFromStore()
        }
        await fulfillment(of: [joined], timeout: 3)
        first.cancel()
        second.cancel()
        let replacement = Task {
            replacementRequested.fulfill()
            return await manager.reloadFromStore()
        }
        await fulfillment(of: [replacementRequested], timeout: 3)
        release.signal()

        let firstResult = await first.value
        let secondResult = await second.value
        let replacementResult = await replacement.value
        XCTAssertFalse(firstResult)
        XCTAssertFalse(secondResult)
        XCTAssertTrue(replacementResult)
        XCTAssertEqual(reads.withLock { $0.enumerations }, 1)
        XCTAssertEqual(reads.withLock { $0.wallets }, 1)
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertNotNil(manager.reviewCatalog())
    }

    func testExternalMutationDuringEnumerationRequiresAFreshSnapshot() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Old inventory is being loaded")
        let notified = expectation(description: "External mutation was observed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocked = Mutex(false)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet" {
                let first = blocked.withLock { value in defer { value = true }; return !value }
                if first { entered.fulfill(); release.wait() }
            }
            return reader.copyMatching(query, result)
        }))
        let load = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 2)
        reader.attributes.append(reader.walletAttributes(id: "new-wallet"))
        reader.walletData["new-wallet"] = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        let external = Task {
            notified.fulfill()
            await manager.handleExternalWalletStoreChange().value
        }
        await fulfillment(of: [notified], timeout: 2)
        release.signal()
        let loaded = await load.value
        await external.value

        XCTAssertTrue(loaded)
        XCTAssertEqual(Set(manager.wallets.map(\.id)), ["wallet", "new-wallet"])
        XCTAssertEqual(manager.loadState, .ready)
    }

    func testKnownExternalChangeWithholdsTheCatalogUntilTheSharedReadCoversIt() async throws {
        let reader = makeReader()
        let entered = expectation(description: "An external inventory read is pending")
        let hold = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
               hold.withLock({ value in defer { value = false }; return value }) {
                entered.fulfill()
                release.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        XCTAssertNotNil(manager.reviewCatalog())
        hold.withLock { $0 = true }
        let first = manager.handleExternalWalletStoreChange()
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertNil(manager.reviewCatalog())
        await fulfillment(of: [entered], timeout: 3)
        reader.attributes = []
        let second = manager.handleExternalWalletStoreChange()
        second.cancel()
        XCTAssertNil(manager.reviewCatalog())
        release.signal()
        await first.value
        await second.value
        XCTAssertEqual(manager.reviewCatalog()?.orderedAccounts.count, 0)
    }

    func testCorruptAndMissingRecordsNeverPublishAPartialSnapshot() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let original = manager.wallets
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data("invalid".utf8)
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertEqual(manager.wallets, original)
        reader.walletReadStatuses["broken"] = errSecDecode
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["wallet"])
        XCTAssertTrue(manager.canExportWallets)
        reader.walletReadStatuses["broken"] = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(manager.canExportWallets)
        reader.walletReadStatuses = [:]
        reader.walletData["broken"] = nil
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertEqual(manager.wallets, original)
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets, original)
    }

    func testFailedStoreRejectsRetainedManagementAndExportActionsWithoutRetrying() async throws {
        let reader = makeReader()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(
            copyMatching: reader.copyMatching,
            add: { _, _ in XCTFail("Failed storage must not be mutated"); return errSecParam },
            update: { _, _ in XCTFail("Failed storage must not be mutated"); return errSecParam },
            delete: { _ in XCTFail("Failed storage must not be mutated"); return errSecParam }
        ))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let access = manager.accessForTesting()
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID,
            credentialIdentity: .init(status: { .current })))
        defer { grant.invalidate() }
        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        let reads = reader.walletReadCount
        for action in 0..<6 {
            do {
                switch action {
                case 0: _ = try await manager.createWallet(access: access)
                case 1: try await manager.delete(wallet: wallet, access: access)
                case 2: try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts, access: access)
                case 3: _ = try await manager.previewSession(wallet: wallet, access: access)
                case 4: _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
                default: _ = try await manager.exportPrivateKey(wallet: wallet, authorization: grant)
                }
                XCTFail("Unavailable storage accepted an action")
            } catch {}
        }
        XCTAssertEqual(reader.walletReadCount, reads)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
    }

    func testColdCorruptCatalogAllowsAuthenticatedBackupOfIndividuallyValidWallets() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        var privateKeyRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.walletCoreJSONPrivateKeyFixture) as? [String: Any])
        privateKeyRecord["address"] = Vectors.walletCoreJSONPrivateKeyAddress.cleanHex
        var accountless = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.ownedMnemonicWalletJSON) as? [String: Any])
        accountless["activeAccounts"] = []
        accountless.removeValue(forKey: "address")
        let markedMnemonic = SecretBytes(utf8: "\u{feff}" + Vectors.abandonMnemonic)
        let password = SecretBytes(copying: Vectors.walletCoreJSONMnemonicPassword)
        defer { markedMnemonic.invalidate(); password.invalidate() }
        let markedKey = try XCTUnwrap(StoredKeyStorage(type: .mnemonic, name: "", payload: markedMnemonic, password: password))
        markedKey.addAccount(.init(address: Vectors.abandonEthereumAddress, coin: .ethereum,
                                   derivation: .default, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: ""))
        let cases: [(WalletSecretExport, Data, Data, String)] = [
            (.privateKey, try JSONSerialization.data(withJSONObject: privateKeyRecord), Vectors.walletCoreJSONPrivateKeyPassword,
             WalletCrypto.hexString(data: Vectors.walletCoreJSONPrivateKeyData)),
            (.mnemonic, Vectors.ownedMnemonicWalletJSON, Vectors.walletCoreJSONMnemonicPassword,
             Vectors.walletCoreJSONMnemonic),
            (.mnemonic, try JSONSerialization.data(withJSONObject: accountless), Vectors.walletCoreJSONMnemonicPassword,
             Vectors.walletCoreJSONMnemonic),
            (.mnemonic, try XCTUnwrap(markedKey.exportJSON()), Vectors.walletCoreJSONMnemonicPassword, Vectors.abandonMnemonic)
        ]
        for (kind, data, password, expected) in cases {
            let reader = makeReader()
            reader.attributes.insert(reader.walletAttributes(id: "broken"), at: 0)
            reader.walletData["broken"] = Data("invalid".utf8)
            reader.walletData["wallet"] = data
            reader.passwordData = password
            let keychain = Keychain(copyMatching: reader.copyMatching,
                add: { _, _ in XCTFail("Backup added a Keychain item"); return errSecParam },
                update: { _, _ in XCTFail("Backup modified a Keychain item"); return errSecParam },
                delete: { _ in XCTFail("Backup deleted a Keychain item"); return errSecParam })
            let manager = WalletsManager(keychain: keychain)
#if os(iOS) || os(visionOS)
            let credentials = WalletCredentials(keychain: keychain, messages: .testingEnglish, authorityID: manager.authorityID,
                vaultHost: SafariApprovalVaultHost(vault: SafariApprovalVault(fileURL: nil), sourceSnapshot: { nil }))
#else
            let credentials = WalletCredentials(keychain: keychain, messages: .testingEnglish, authorityID: manager.authorityID)
#endif
            await assertWalletReload(manager, succeeds: false)
            XCTAssertEqual(manager.loadState, .failed(.corrupt))
            XCTAssertFalse(manager.isStoreReady)
            XCTAssertTrue(manager.wallets.isEmpty)
            XCTAssertNil(manager.reviewCatalog())
            XCTAssertThrowsError(try manager.repository.validity.token())
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), ["wallet"])
            let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
            XCTAssertFalse(manager.canEdit(wallet))
            XCTAssertTrue(manager.canExport(wallet))
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: kind)
            XCTAssertNil(try credentials.verify(password: "wrong password", challenge: challenge))
            let grant = try XCTUnwrap(credentials.verify(password: String(decoding: password, as: UTF8.self), challenge: challenge))
            let secret: WalletExportedSecret
            switch kind {
            case .privateKey: secret = try await manager.exportPrivateKey(wallet: wallet, authorization: grant)
            case .mnemonic: secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            }
            defer { secret.invalidate() }
            let current = try await manager.validateCurrentExport(secret)
            XCTAssertTrue(current)
            var exported = ""
            XCTAssertTrue(secret.withText { exported = $0 })
            XCTAssertEqual(exported, expected)
            let validation = await manager.validateWalletInput(exported)
            XCTAssertTrue(validation.canSubmit)
            XCTAssertEqual(reader.walletData["wallet"], data)
            XCTAssertEqual(reader.walletData["broken"], Data("invalid".utf8))

            reader.walletData["wallet"] = Data("changed".utf8)
            let stale = try await manager.validateCurrentExport(secret)
            XCTAssertFalse(stale)
            do {
                _ = try await manager.makeExportChallenge(wallet: wallet, kind: kind)
                XCTFail("A replaced wallet must be reloaded before recovery")
            } catch {}
            await assertWalletReload(manager, succeeds: false)
            XCTAssertFalse(manager.canExportWallets)
            XCTAssertFalse(secret.withText { _ in XCTFail("A recovery export survived removal of its source") })
        }
    }

    func testAccountlessMnemonicOffersEditingInAHealthyCatalogAndOnlyMnemonicBackupInRecovery() async throws {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        record["activeAccounts"] = []
        record.removeValue(forKey: "address")
        let data = try JSONSerialization.data(withJSONObject: record)
        XCTAssertNoThrow(try WalletStoredKey.importUserJSON(json: data))
        let reader = makeReader()
        reader.walletData["wallet"] = data
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        reader.attributes.append(reader.walletAttributes(id: "healthy"))
        reader.walletData["healthy"] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))

        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        XCTAssertTrue(wallet.accounts.isEmpty)
        XCTAssertTrue(manager.canEdit(wallet))
        XCTAssertFalse(manager.canExport(wallet))
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            XCTFail("An accountless wallet received a backup challenge")
        } catch WalletsManager.Error.unreadableBackup {}
        let catalog = try XCTUnwrap(manager.reviewCatalog())
        XCTAssertEqual(Set(catalog.orderedAccounts.map(\.walletId)), ["healthy"])
        XCTAssertNil(WalletSnapshotValidation.wallets(catalog: WalletAccountCatalog(snapshots: [wallet]),
            walletRecords: [(id: wallet.id, data: data)]))
#if os(iOS) || os(visionOS)
        var source = try await manager.repository.safariApprovalSourceSnapshot()
        defer { source?.resetSecrets() }
        XCTAssertEqual(source?.wallets.map(\.walletID), ["healthy"])
#endif

        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(Set(manager.walletsForDisplay.map(\.id)), ["healthy", "wallet"])
        XCTAssertFalse(manager.canEdit(wallet))
        XCTAssertTrue(manager.canExport(wallet))
        XCTAssertNil(manager.reviewCatalog())
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
            XCTFail("Recovery authorized an accountless private-key backup")
        } catch WalletsManager.Error.unreadableBackup {}
    }

    func testAccountlessRecoveryCannotBindAnOldSelectionToAReplacementMnemonic() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let password = SecretBytes(copying: Vectors.walletCoreJSONMnemonicPassword)
        defer { password.invalidate() }
        func accountless(_ phrase: String) throws -> StoredKeyStorage {
            let bytes = SecretBytes(utf8: phrase)
            defer { bytes.invalidate() }
            return try XCTUnwrap(StoredKeyStorage(type: .mnemonic, name: "", payload: bytes, password: password))
        }
        let original = try accountless(Vectors.walletCoreJSONMnemonic)
        let replacement = try accountless(Vectors.abandonMnemonic)
        reader.walletData["wallet"] = try XCTUnwrap(original.exportJSON())
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let old = try XCTUnwrap(manager.walletsForDisplay.first)
        XCTAssertTrue(old.accounts.isEmpty)
        XCTAssertTrue(manager.canExport(old))

        reader.walletData[old.id] = try XCTUnwrap(replacement.exportJSON())
        do {
            _ = try await manager.makeExportChallenge(wallet: old, kind: .mnemonic)
            XCTFail("A changed recovery source must require a new selection")
        } catch WalletsManager.Error.keychainAccessFailure {}
        let current = try XCTUnwrap(manager.walletsForDisplay.first)
        XCTAssertEqual(current.id, old.id)
        XCTAssertEqual(current.accounts, old.accounts)
        XCTAssertFalse(manager.canExport(old))
        XCTAssertTrue(manager.canExport(current))
        XCTAssertThrowsError(try manager.repository.validity.token(forExporting: old))
        do {
            _ = try await manager.makeExportChallenge(wallet: old, kind: .mnemonic)
            XCTFail("A stale warning could authorize the replacement wallet")
        } catch WalletsManager.Error.keychainAccessFailure {}
        let challenge = try await manager.makeExportChallenge(wallet: current, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        defer { grant.invalidate() }
        do {
            _ = try await manager.exportMnemonic(wallet: old, authorization: grant)
            XCTFail("A replacement grant exported the old selection")
        } catch WalletsManager.Error.keychainAccessFailure {}

        replacement.name = "Renamed"
        reader.walletData[current.id] = try XCTUnwrap(replacement.exportJSON())
        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(manager.canExport(current))
        let exported = try await exportMnemonicForTesting(manager: manager, wallet: current)
        XCTAssertEqual(exported, Vectors.abandonMnemonic)
    }

    func testAccountlessRecoveryRejectsAnInvalidEncryptedMnemonic() async throws {
        let password = SecretBytes(utf8: "password")
        let invalidPhrase = SecretBytes(utf8: Array(repeating: "abandon", count: 12).joined(separator: " "))
        defer { password.invalidate(); invalidPhrase.invalidate() }
        let key = try XCTUnwrap(StoredKeyStorage(type: .mnemonic, name: "", payload: invalidPhrase, password: password))
        let reader = makeReader()
        reader.walletData["wallet"] = try XCTUnwrap(key.exportJSON())
        reader.passwordData = Data("password".utf8)
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        do {
            let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            secret.invalidate()
            XCTFail("Recovery revealed an invalid mnemonic")
        } catch WalletsManager.Error.unreadableBackup {}
    }

    func testOrdinaryBackupRejectsAnAddressTheMnemonicDoesNotControl() async throws {
        let reader = makeReader()
        reader.walletData["wallet"] = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        do {
            _ = try await exportMnemonicForTesting(manager: manager, wallet: wallet)
            XCTFail("Mnemonic export accepted a mismatched account")
        } catch WalletsManager.Error.unreadableBackup {}
        do {
            _ = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet)
            XCTFail("Private key export accepted a mismatched account")
        } catch WalletsManager.Error.unreadableBackup {}
    }

    func testFailedBackupRecheckReportsReadErrorOnlyForCurrentRecovery() async throws {
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        reader.walletData["wallet"] = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let failRead = Mutex<(@Sendable () -> Bool)?>(nil)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
               failRead.withLock({ $0?() == true }) {
                return errSecInteractionNotAllowed
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager, succeeds: false)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let validity = manager.repository.validity
        for invalidate in [false, true] {
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
            let readsBeforeExport = reader.walletReadCount
            failRead.withLock { callback in
                callback = {
                    guard reader.walletReadCount > readsBeforeExport else { return false }
                    if invalidate { validity.noteExternalChange() }
                    return true
                }
            }
            defer { failRead.withLock { $0 = nil } }
            do {
                let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
                secret.invalidate()
                XCTFail("Export accepted a mismatched account")
            } catch WalletCredentialError.failedToRead(errSecInteractionNotAllowed) where !invalidate {
            } catch WalletKeyStoreError.invalidKey where invalidate {}
        }
    }

    func testMnemonicExportRechecksAccountsAfterHealthyLoad() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = makeReader()
        reader.walletData["wallet"] = Vectors.walletCoreJSONMnemonicFixture
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)

        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        record.removeValue(forKey: "address")
        let invalidAccounts: [[[String: Any]]] = [
            [],
            [["coin": 42, "address": wallet.accounts[0].address, "derivationPath": wallet.accounts[0].derivationPath]],
            [["coin": 60, "address": "invalid address", "derivationPath": wallet.accounts[0].derivationPath]],
        ]
        for accounts in invalidAccounts {
            record["activeAccounts"] = accounts
            reader.walletData["wallet"] = try JSONSerialization.data(withJSONObject: record)
            do {
                let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
                let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
                defer { grant.invalidate() }
                let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
                secret.invalidate()
                XCTFail("Export accepted invalid stored accounts")
            } catch WalletsManager.Error.unreadableBackup {}
        }
    }

    func testAccountBackupDistinguishesMalformedRecordFromRemovedAccount() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = makeReader()
        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)

        reader.walletData["wallet"] = Data("invalid".utf8)
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
            XCTFail("A malformed record received a backup challenge")
        } catch WalletsManager.Error.unreadableBackup {}

        reader.walletData["wallet"] = Vectors.walletCoreJSONMnemonicFixture
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
            XCTFail("A removed account received a backup challenge")
        } catch WalletKeyStoreError.accountNotFound {}
    }

    func testFreshBackupReportsMissingPasswordOnlyForAnExistingWallet() async throws {
        let reader = makeReader()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        reader.passwordData = nil

        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
            XCTFail("Backup accepted a wallet without its password")
        } catch WalletsManager.Error.unreadableBackup {}

        reader.walletData[wallet.id] = nil
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
            XCTFail("Backup accepted a removed wallet")
        } catch WalletsManager.Error.keychainAccessFailure {}
    }

    func testCopyValidationReportsMissingPasswordOnlyForCurrentExport() async throws {
        let reader = makeReader()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let secret = try await manager.exportPrivateKey(wallet: wallet, authorization: grant)
        defer { secret.invalidate() }
        reader.passwordData = nil

        let passiveValidation = try await manager.validateCurrentExport(secret)
        XCTAssertFalse(passiveValidation)
        do {
            _ = try await manager.validateCurrentExport(secret, forCopy: true)
            XCTFail("Copy accepted an export without its password")
        } catch WalletsManager.Error.unreadableBackup {}

        reader.walletData[wallet.id] = nil
        let removedValidation = try await manager.validateCurrentExport(secret, forCopy: true)
        XCTAssertFalse(removedValidation)
    }

    func testBackupReadErrorPreservesPublicActionsUntilRemovalIsConfirmed() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        reader.attributesStatus = errSecIO
        reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
            XCTFail("An unavailable wallet received a challenge")
        } catch WalletCredentialError.failedToRead(let status) {
            XCTAssertEqual(status, errSecInteractionNotAllowed)
        }
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        reader.walletReadStatuses = [:]
        reader.walletData[wallet.id] = nil
        do {
            _ = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
            XCTFail("A removed wallet received a challenge")
        } catch WalletsManager.Error.keychainAccessFailure {}
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
    }

    func testHealthyWalletBackupRejectsAValidReplacementBeforeAuthentication() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = makeReader()
        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let displayed = try XCTUnwrap(manager.wallets.first)

        let password = SecretBytes(copying: Vectors.walletCoreJSONMnemonicPassword)
        let phrase = SecretBytes(utf8: Vectors.abandonMnemonic)
        defer { password.invalidate(); phrase.invalidate() }
        let replacement = try XCTUnwrap(StoredKeyStorage(type: .mnemonic, name: "", payload: phrase, password: password))
        replacement.addAccount(.init(address: Vectors.abandonEthereumAddress, coin: .ethereum,
            derivation: .default, derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: ""))
        reader.walletData["wallet"] = try XCTUnwrap(replacement.exportJSON())
        do {
            _ = try await manager.makeExportChallenge(wallet: displayed, kind: .mnemonic)
            XCTFail("A backup challenge bound the replacement wallet")
        } catch WalletsManager.Error.keychainAccessFailure {}

        let current = try XCTUnwrap(manager.wallets.first)
        XCTAssertNotEqual(current.accounts, displayed.accounts)
        let challenge = try await manager.makeExportChallenge(wallet: current, kind: .mnemonic)
        challenge.invalidate()
    }

    func testBackupChallengeAndGrantRejectReencryptedMaterialWithIdenticalAccounts() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = makeReader()
        let original = Vectors.ownedMnemonicWalletJSON
        reader.walletData["wallet"] = original
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let old = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(old.accounts.first)
        let key = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.walletCoreJSONMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum))
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(key.exportJSON())) as? [String: Any])
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        record["crypto"] = try XCTUnwrap(updated["crypto"])
        let replacement = try JSONSerialization.data(withJSONObject: record)
        reader.walletData[old.id] = replacement
        for kind in [WalletSecretExport.mnemonic, .privateKey] {
            do {
                _ = try await manager.makeExportChallenge(wallet: old, account: kind == .privateKey ? account : nil, kind: kind)
                XCTFail("A changed record issued a challenge for the old selection")
            } catch WalletsManager.Error.keychainAccessFailure {}
        }

        let current = try XCTUnwrap(manager.wallets.first)
        XCTAssertEqual(current.accounts, old.accounts)
        XCTAssertFalse(current.hasSameAccountSource(as: old))
        XCTAssertFalse(manager.canExport(old))
        XCTAssertTrue(manager.canExport(current))
        let unbound = WalletSnapshot(id: current.id, isMnemonic: true, accounts: current.accounts)
        XCTAssertFalse(manager.canExport(unbound))
        do {
            _ = try await manager.makeExportChallenge(wallet: unbound, kind: .mnemonic)
            XCTFail("A wallet without a source received a backup challenge")
        } catch WalletsManager.Error.keychainAccessFailure {}
        func grant(_ kind: WalletSecretExport) async throws -> WalletAuthenticationGrant {
            let challenge = try await manager.makeExportChallenge(wallet: current, account: kind == .privateKey ? account : nil, kind: kind)
            return try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        }
        let mnemonic = try await grant(.mnemonic)
        let privateKey = try await grant(.privateKey)
        defer { mnemonic.invalidate(); privateKey.invalidate() }
        reader.walletData[old.id] = original
        await assertWalletReload(manager)
        reader.walletData[old.id] = replacement
        do {
            _ = try await manager.exportMnemonic(wallet: old, authorization: mnemonic)
            XCTFail("Matching grant and storage bypassed the caller's material binding")
        } catch WalletsManager.Error.keychainAccessFailure {}
        do {
            _ = try await manager.exportPrivateKey(wallet: old, account: account, authorization: privateKey)
            XCTFail("Matching grant and storage bypassed the selected account's wallet binding")
        } catch WalletsManager.Error.keychainAccessFailure {}

        record["name"] = "Renamed"
        reader.walletData[current.id] = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted])
        await assertWalletReload(manager)
        XCTAssertTrue(manager.canExport(current))
        let backup = try await exportMnemonicForTesting(manager: manager, wallet: current)
        XCTAssertEqual(backup, Vectors.walletCoreJSONMnemonic)
    }

    func testAvailableWalletCanStartBackupWhileNamesAreLoading() async throws {
        for corruptSibling in [false, true] {
            let reader = makeReader()
            reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
            if corruptSibling {
                reader.attributes.append(reader.walletAttributes(id: "broken"))
                reader.walletData["broken"] = Data()
            }
            let readingNames = expectation(description: "Name read started")
            let backupReady = expectation(description: "Catalog and backup challenge available")
            let release = DispatchSemaphore(value: 0)
            let storage = MetadataPreferenceStorage()
            storage.onSynchronize = { _ in
                readingNames.fulfill()
                _ = release.wait(timeout: .now() + 6)
                return true
            }
            let metadata = WalletsMetadataService(storage: storage)
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), metadata: metadata)
            let backup = Task {
                await assertWalletReload(manager, succeeds: !corruptSibling)
                let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
                let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
                challenge.invalidate()
                backupReady.fulfill()
            }
            await fulfillment(of: [readingNames, backupReady], timeout: 3)
            release.signal()
            try await backup.value
            await manager.waitForNamesReload()
        }
    }

    func testNamesCanBeRetriedWithoutReloadingWallets() async throws {
        let reader = makeReader()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "WalletNames.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        try Defaults.writeNames(["wallet": "Saved name"], to: storage)
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage, fileLock: Defaults.namesLock(in: directory)))
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), metadata: metadata)
        let holder = Defaults.namesLock(in: directory)
        XCTAssertTrue(try holder.tryAcquire())
        defer { holder.release() }
        await assertWalletReload(manager)
        await manager.waitForNamesReload()
        XCTAssertFalse(metadata.namesReadPending)
        let wallet = try XCTUnwrap(manager.wallets.first)
        XCTAssertNil(metadata.getWalletName(wallet: wallet))
        let reads = reader.walletReadCount
        let refreshed = expectation(forNotification: .walletDisplayNamesChanged, object: nil) { _ in
            metadata.getWalletName(wallet: wallet) == "Saved name"
        }
        holder.release()
        await metadata.reload()
        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(reader.walletReadCount, reads)
        XCTAssertTrue(manager.isStoreReady)
    }

    func testExternalNameChangeRefreshesLabelsWithoutInvalidatingRecovery() async throws {
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        let suite = "WalletNames.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        let metadata = WalletsMetadataService(storage: storage)
        let center = NotificationCenter()
        let notifications = WalletStoreChangeNotifications(postLocalChange: { XCTFail("Label refresh reported a source change") }, postMutation: {},
            startObserving: { center.addObserver($0, selector: $1, name: .walletNamesChanged, object: nil) },
            stopObserving: { center.removeObserver($0) }, isExternalChange: { _ in true })
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), notifications: notifications,
                                     metadata: metadata)
        _ = await manager.start()
        await manager.waitForNamesReload()
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let token = try manager.repository.validity.token(forExporting: wallet)
        let reads = reader.walletReadCount
        let refreshed = expectation(forNotification: .walletDisplayNamesChanged, object: nil) { _ in
            metadata.getWalletName(wallet: wallet) == "Migrated"
        }
        try Defaults.writeNames([wallet.id: "Migrated"], to: storage)
        center.post(name: .walletNamesChanged, object: nil)
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Migrated")
        XCTAssertEqual(reader.walletReadCount, reads)
        XCTAssertTrue(token.isCurrent)
    }

    func testRecoveryRetryPublishesChangedNamesWithoutInvalidatingExport() async throws {
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "WalletRecoveryNames." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let storage = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        try Defaults.writeNames(["wallet": "Saved name"], to: storage)
        let keychain = Keychain(copyMatching: reader.copyMatching)
        let metadata = WalletsMetadataService(preferences: Defaults(storage: storage, fileLock: Defaults.namesLock(in: directory)))
        var publications = 0
        let manager = WalletsManager(keychain: keychain, publishLocalChange: { publications += 1 }, metadata: metadata)
        let holder = Defaults.namesLock(in: directory)
        XCTAssertTrue(try holder.tryAcquire())
        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(metadata.namesReadPending)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let token = try manager.repository.validity.token(forExporting: wallet)
        XCTAssertNil(metadata.getWalletName(wallet: wallet))
        XCTAssertEqual(publications, 0)

        let refreshed = expectation(forNotification: .walletDisplayNamesChanged, object: nil) { _ in
            metadata.getWalletName(wallet: wallet) == "Saved name"
        }
        holder.release()
        await assertWalletReload(manager, succeeds: false)
        await manager.waitForNamesReload()
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertEqual(metadata.getWalletName(wallet: wallet), "Saved name")
        XCTAssertEqual(publications, 0)
        await assertWalletReload(manager, succeeds: false)
        await manager.waitForNamesReload()
        XCTAssertEqual(publications, 0)
        XCTAssertTrue(token.isCurrent)
    }

    func testMalformedStoredAccountsPreserveSnapshotAndRejectEditsWithoutWriting() async throws {
        let reader = makeReader()
        let writes = Mutex(0)
        var publications = 0
        let manager = WalletsManager(keychain: Keychain(
            copyMatching: reader.copyMatching,
            add: { _, _ in writes.withLock { $0 += 1 }; return errSecParam },
            update: { _, _ in writes.withLock { $0 += 1 }; return errSecParam },
            delete: { _ in writes.withLock { $0 += 1 }; return errSecParam }
        ), publishLocalChange: { publications += 1 })
        await assertWalletReload(manager)
        let original = manager.wallets
        let wallet = try XCTUnwrap(original.first)
        let access = manager.accessForTesting()
        defer { access.invalidate() }
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(
            with: WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        ) as? [String: Any])
        let account: [String: Any] = [
            "address": wallet.accounts[0].address,
            "coin": wallet.accounts[0].coin.rawValue,
            "derivationPath": wallet.accounts[0].derivationPath,
        ]
        let malformedAccounts: [Any] = [
            [],
            [account, ["address": wallet.accounts[0].address]],
            [account, ["derivationPath": wallet.accounts[0].derivationPath]],
            [account, ["address": 42, "derivationPath": wallet.accounts[0].derivationPath]],
            [account, "invalid entry"] as [Any],
            ["unexpected": "object"],
            NSNull(),
        ]

        for malformed in malformedAccounts {
            var object = fixture
            object["activeAccounts"] = malformed
            let data = try JSONSerialization.data(withJSONObject: object)
            reader.walletData["wallet"] = data

            await assertWalletReload(manager, succeeds: false)

            XCTAssertEqual(manager.loadState, .failed(.corrupt))
            XCTAssertEqual(manager.wallets, original)
            XCTAssertEqual(publications, 1)
            XCTAssertNil(WalletSnapshotValidation.wallets(
                catalog: WalletAccountCatalog(snapshots: original), walletRecords: [(id: "wallet", data: data)]
            ))
            do {
                try await manager.update(wallet: wallet, enabledAccounts: wallet.accounts, access: access)
                XCTFail("Corrupt storage accepted an edit")
            } catch {}
            XCTAssertEqual(reader.walletData["wallet"], data)
            XCTAssertEqual(writes.withLock { $0 }, 0)
        }

        reader.walletData["wallet"] = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets, original)
    }

    func testUnchangedRecoveryRefreshKeepsExportAvailableUntilAnExternalChange() async throws {
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data("invalid".utf8)
        let entered = expectation(description: "Refreshing corrupt inventory")
        let hold = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
               hold.withLock({ value in defer { value = false }; return value }) {
                entered.fulfill()
                release.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager, succeeds: false)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let token = try manager.repository.validity.token(forExporting: wallet)
        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(token.isCurrent)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        hold.withLock { $0 = true }
        let refresh = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(manager.offersWalletRecovery)
        XCTAssertTrue(token.isCurrent)

        let changed = manager.handleExternalWalletStoreChange()
        XCTAssertFalse(token.isCurrent)
        XCTAssertFalse(manager.canExportWallets)
        XCTAssertFalse(manager.canEdit(wallet))
        XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
        release.signal()
        _ = await refresh.value
        await changed.value
        XCTAssertTrue(manager.offersWalletRecovery)
        XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertFalse(token.isCurrent)
        XCTAssertNoThrow(try manager.repository.validity.token(forExporting: wallet))
    }

    func testChangedRecoveryPublishesOnceWithoutCreatingACompleteSnapshot() async throws {
        let reader = makeReader()
        reader.attributes.append(reader.walletAttributes(id: "broken"))
        reader.walletData["broken"] = Data("invalid".utf8)
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let wallet = try XCTUnwrap(manager.walletsForDisplay.first)
        let token = try manager.repository.validity.token(forExporting: wallet)
        let publications = Mutex([[String]]())
        let observer = NotificationCenter.default.addObserver(forName: .walletsLoadStateChanged, object: manager, queue: .main) { _ in
            MainActor.assumeIsolated {
                XCTAssertEqual(manager.loadState, .failed(.corrupt))
                XCTAssertFalse(manager.hasLoadedSnapshot)
                XCTAssertTrue(manager.wallets.isEmpty)
                publications.withLock { $0.append(manager.walletsForDisplay.map(\.id)) }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        reader.attributes.append(reader.walletAttributes(id: "another-wallet"))
        reader.walletData["another-wallet"] = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
        await assertWalletReload(manager, succeeds: false)
        XCTAssertFalse(token.isCurrent)
        XCTAssertNil(manager.reviewCatalog())
        XCTAssertEqual(publications.withLock { $0 }, [["another-wallet", "wallet"]])

        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(publications.withLock { $0.count }, 1)
        XCTAssertTrue(manager.offersWalletRecovery)
    }

    func testHealthyReloadPreservesValidityAndReadyPresentation() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let token = try manager.repository.validity.token()
        let states = Mutex([WalletsManager.LoadState]())
        let observer = NotificationCenter.default.addObserver(forName: .walletsLoadStateChanged, object: manager, queue: .main) { _ in
            let state = MainActor.assumeIsolated { manager.loadState }
            states.withLock { $0.append(state) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await assertWalletReload(manager)
        XCTAssertNoThrow(try manager.repository.validity.validate(token))
        XCTAssertTrue(states.withLock { $0 }.isEmpty)
        XCTAssertTrue(manager.isStoreReady)
    }

    func testSupersededReloadCannotServeAnOlderPublishedCatalog() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Refresh reached the changed store")
        let blockNextRead = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
               blockNextRead.withLock({ block in defer { block = false }; return block }) {
                entered.fulfill()
                release.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        reader.attributes = []
        blockNextRead.withLock { $0 = true }
        let refresh = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 5)

        let newerReadFinished = DispatchSemaphore(value: 0)
        let newer = Task.detached { [repository = manager.repository] in
            let result = await repository.load()
            newerReadFinished.signal()
            return result
        }
        release.signal()
        XCTAssertEqual(newerReadFinished.wait(timeout: .now() + 5), .success)
        guard case .loaded(let current) = await newer.value else { return XCTFail("Expected newer repository snapshot") }
        XCTAssertTrue(current.wallets.isEmpty)
        let succeeded = await refresh.value
        XCTAssertFalse(succeeded)
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])
        XCTAssertNil(manager.reviewCatalog())

        await assertWalletReload(manager)
        XCTAssertTrue(manager.wallets.isEmpty)
        XCTAssertNotNil(manager.reviewCatalog())
    }

    func testRepositoryFailureClosesAccessBeforeManagerPublicationAndRecoveryCannotReviveOldWork() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let original = manager.wallets
        let validity = manager.repository.validity
        let token = try validity.token()
        reader.attributesStatus = errSecInteractionNotAllowed
        guard case .failed = await manager.repository.load() else { return XCTFail("Read failure was not observed") }
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertFalse(manager.isStoreReady)
        XCTAssertNil(manager.reviewCatalog())
        XCTAssertThrowsError(try validity.validate(token))
        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets, original)
        XCTAssertThrowsError(try validity.validate(token))
        XCTAssertNoThrow(try validity.validate(validity.token()))
    }

    func testCancelledInventoryReadPreservesObservedCorruptionWithoutPublishingPartialRecovery() async throws {
        for (corrupt, cancelledID) in [(false, "b"), (true, "b"), (true, "wallet")] {
            let reader = makeReader()
            let data = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture
            for id in ["a", "b"] {
                reader.attributes.append(reader.walletAttributes(id: id))
                reader.walletData[id] = data
            }
            let cancelRead = Mutex(false)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                let status = reader.copyMatching(query, result)
                if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.\(cancelledID)",
                   cancelRead.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
                return status
            }))
            await assertWalletReload(manager)
            let token = try manager.repository.validity.token()
            if corrupt { reader.walletData[cancelledID] = Data("invalid".utf8) }
            cancelRead.withLock { $0 = true }

            let task = Task { await manager.repository.load() }
            guard case .cancelled = await task.value else { return XCTFail("Expected a cancelled inventory read") }

            XCTAssertEqual(token.isCurrent, !corrupt)
            XCTAssertEqual(manager.isStoreReady, !corrupt)
            XCTAssertEqual(manager.reviewCatalog() != nil, !corrupt)
            XCTAssertFalse(manager.offersWalletRecovery)
            XCTAssertTrue(manager.repository.validity.snapshot.recoveryWallets.isEmpty)
            cancelRead.withLock { $0 = false }
            reader.walletData[cancelledID] = data
            await assertWalletReload(manager)
            XCTAssertEqual(token.isCurrent, !corrupt)
        }
    }

    func testMutationRevisionAndOlderLoadCannotHealAnObservedFailure() throws {
        let validity = WalletStoreValidity()
        validity.recordLoad(.valid, revision: 1, observedExternalChange: 0)
        let token = try validity.token()
        validity.recordLoad(.corrupt(recoveryWallets: []), revision: 3, observedExternalChange: 0)
        validity.recordLoad(.valid, revision: 2, observedExternalChange: 0)
        validity.recordMutation(.init(revision: 4, externalChangeRevision: 0, wallets: []))
        XCTAssertEqual(validity.snapshot.status, .loaded(.corrupt(recoveryWallets: [])))
        XCTAssertThrowsError(try validity.token())
        validity.recordLoad(.valid, revision: 5, observedExternalChange: 0)
        XCTAssertThrowsError(try validity.validate(token))
        XCTAssertNoThrow(try validity.validate(validity.token()))
    }

    func testCancellationDuringFailurePublicationCannotRestoreReadyState() async throws {
        let reader = makeReader()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let observer = NotificationCenter.default.addObserver(forName: .walletsLoadStateChanged, object: manager, queue: .main) { _ in
            MainActor.assumeIsolated {
                if case .failed = manager.loadState { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        reader.attributesStatus = errSecInteractionNotAllowed
        let result = await manager.reloadFromStore()
        XCTAssertFalse(result)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(manager.isStoreReady)
        XCTAssertEqual(manager.wallets.count, 1)
    }

    func testCancelledCallerCannotHideSharedFailureAndRecoveryCannotReviveOldTokens() async throws {
        let reader = makeReader()
        let entered = expectation(description: "Refresh started")
        let joined = expectation(description: "New caller joined")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = Mutex(0)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true {
                let count = reads.withLock { $0 += 1; return $0 }
                if count == 2 {
                    entered.fulfill()
                    release.wait()
                    return errSecInteractionNotAllowed
                }
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let token = try manager.repository.validity.token()
        let old = Task { await manager.reloadFromStore() }
        await fulfillment(of: [entered], timeout: 3)
        old.cancel()
        let replacement = Task {
            joined.fulfill()
            return await manager.reloadFromStore()
        }
        await fulfillment(of: [joined], timeout: 3)
        release.signal()
        let oldResult = await old.value
        let sharedResult = await replacement.value
        XCTAssertFalse(oldResult)
        XCTAssertFalse(sharedResult)
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertFalse(manager.isStoreReady)
        XCTAssertThrowsError(try manager.repository.validity.validate(token))
        XCTAssertEqual(manager.wallets.count, 1)
        await assertWalletReload(manager)
        XCTAssertEqual(reads.withLock { $0 }, 3)
        XCTAssertTrue(manager.isStoreReady)
        XCTAssertThrowsError(try manager.repository.validity.validate(token))
    }

#if os(iOS) || os(visionOS)
    func testVaultCatalogReadFailureInvalidatesTokensAndPublishesFailure() async throws {
        for failure in [WalletsManager.LoadFailure.unavailable, .corrupt] {
            let reader = makeReader()
            reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            await assertWalletReload(manager)
            let token = try manager.repository.validity.token()
            let readSource = manager.makeSafariApprovalSourceReader()
            switch failure {
            case .unavailable: reader.walletReadStatuses["wallet"] = errSecInteractionNotAllowed
            case .corrupt: reader.attributes.append(reader.walletAttributes(id: "wallet"))
            }
            do {
                _ = try await readSource()
                XCTFail("The vault accepted a failed catalog read")
            } catch WalletCredentialError.failedToRead(errSecInteractionNotAllowed) {
                XCTAssertEqual(failure, .unavailable)
            } catch WalletsManager.LoadFailure.corrupt {
                XCTAssertEqual(failure, .corrupt)
            }
            XCTAssertEqual(manager.loadState, .failed(failure))
            XCTAssertThrowsError(try manager.repository.validity.validate(token))
            reader.walletReadStatuses = [:]
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            var source = try await readSource()
            defer { source?.resetSecrets() }
            XCTAssertEqual(source?.wallets.map(\.walletID), ["wallet"])
            XCTAssertEqual(manager.loadState, .failed(failure))
            await assertWalletReload(manager)
            XCTAssertThrowsError(try manager.repository.validity.validate(token))
        }
    }

    func testCancelledVaultCatalogReadPreservesValidStore() async throws {
        let reader = makeReader()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        let cancelEnumeration = Mutex(false)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
               cancelEnumeration.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let token = try manager.repository.validity.token()
        cancelEnumeration.withLock { $0 = true }
        let readSource = manager.makeSafariApprovalSourceReader()
        let task = Task { try await readSource() }
        do {
            _ = try await task.value
            XCTFail("Cancelled vault enumeration returned a snapshot")
        } catch is CancellationError {}
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertNoThrow(try manager.repository.validity.validate(token))
    }
#endif

    private func makeReader() -> KeychainCopyMatchingStub {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        return reader
    }
}

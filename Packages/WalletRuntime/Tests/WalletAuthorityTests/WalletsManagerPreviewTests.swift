import WalletDomain
// ∅ 2026 lil org

import Foundation
import Synchronization
import Security
import XCTest
@testable import WalletAuthority
import WalletRuntimeTestSupport

private typealias Vectors = WalletCoreProxyTestVectors

@MainActor
final class WalletsManagerPreviewTests: XCTestCase {

    private enum PreviewTestError: Error {
        case failed
    }

    private let mnemonic = Vectors.abandonMnemonic

    func testRepositoryReadsStayOffTheMainActor() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONPrivateKeyFixture]
        let readThreads = Mutex([Bool]())
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            readThreads.withLock { $0.append(Thread.isMainThread) }
            return reader.copyMatching(query, result)
        }))

        await assertWalletReload(manager)

        let reads = readThreads.withLock { $0 }
        XCTAssertFalse(reads.isEmpty)
        XCTAssertFalse(reads.contains(true))
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])
    }

    func testCancelledPreviewPreparationDoesNotReturnASession() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let readingPassword = expectation(description: "Preview read its password off the main actor")
        let holdPreview = Mutex(false)
        let releaseRead = DispatchSemaphore(value: 0)
        defer { releaseRead.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            let attributes = query as NSDictionary
            if attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.password", holdPreview.withLock({ $0 }) {
                readingPassword.fulfill()
                releaseRead.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let access = manager.accessForTesting()
        holdPreview.withLock { $0 = true }
        let preview = Task { try await manager.repository.previewSession(wallet: wallet, access: access, authorityID: manager.authorityID) }
        await fulfillment(of: [readingPassword], timeout: 2)

        preview.cancel()
        releaseRead.signal()

        do {
            _ = try await preview.value
            XCTFail("Cancelled preparation returned a session")
        } catch is CancellationError {
        }
    }

    func testPreviewSessionAllowsStoredJSONReformattingDuringPreparation() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let repository = WalletRepository(keychain: Keychain(copyMatching: { query, result in
            let attributes = query as NSDictionary
            if attributes[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
               reader.walletReadCount > 0 {
                result?.pointee = (Vectors.walletCoreJSONMnemonicFixture + Data([32])) as CFData
                return errSecSuccess
            }
            return reader.copyMatching(query, result)
        }))
        let authorityID = UUID()
        let access = walletAccessForTesting(authorityID: authorityID)
        let wallet = WalletSnapshot(try XCTUnwrap(WalletContainer(validating: "wallet", data: Vectors.walletCoreJSONMnemonicFixture)))
        let session = try await repository.previewSession(wallet: wallet, access: access, authorityID: authorityID)
        defer { session.invalidate() }
        let accounts = try await session.previewAccounts(page: 0)
        XCTAssertFalse(accounts.isEmpty)
    }

    func testRemovedWalletBeforePreviewRefreshesTheStaleCatalogOnce() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet"), reader.walletAttributes(id: "sibling")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON, "sibling": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        var publications = 0
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), publishLocalChange: { publications += 1 })
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let access = manager.accessForTesting()
        reader.attributes = [reader.walletAttributes(id: "sibling")]
        reader.walletData[wallet.id] = nil

        for _ in 0..<2 {
            do {
                _ = try await manager.previewSession(wallet: wallet, access: access)
                XCTFail("A removed wallet returned a preview")
            } catch WalletsManager.Error.accountSourceChanged {}
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertEqual(manager.wallets.map(\.id), ["sibling"])
            XCTAssertEqual(publications, 2)
        }
    }

    func testTemporaryPreviewReadFailuresDoNotRetireTheDisplayedWallet() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        var publications = 0
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), publishLocalChange: { publications += 1 })
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let access = manager.accessForTesting()

        for status in [errSecInteractionNotAllowed, errSecIO] {
            reader.walletReadStatuses[wallet.id] = status
            do {
                _ = try await manager.previewSession(wallet: wallet, access: access)
                XCTFail("An unavailable wallet returned a preview")
            } catch WalletCredentialError.failedToRead(let error) {
                XCTAssertEqual(error, status)
            }
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertNotNil(manager.currentWallet(id: wallet.id))
            XCTAssertEqual(publications, 1)
        }
        reader.walletReadStatuses = [:]
        let session = try await manager.previewSession(wallet: wallet, access: access)
        defer { session.invalidate() }
        let page = try await session.previewAccounts(page: 0)
        XCTAssertTrue(wallet.hasAccountMatching(try XCTUnwrap(page.first)))
    }

    func testPreviewCreationRejectsReplacementBeforeAndDuringPreparation() async throws {
        let alternate = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for duringPreparation in [false, true] {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let intercept = Mutex(false)
            let publications = Mutex(0)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                let status = reader.copyMatching(query, result)
                if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
                   intercept.withLock({ value in defer { value = false }; return value }) {
                    reader.walletData["wallet"] = alternate
                }
                return status
            }), publishLocalChange: { publications.withLock { $0 += 1 } })
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
            if duringPreparation { intercept.withLock { $0 = true } }
            else { reader.walletData["wallet"] = alternate }
            let access = manager.accessForTesting()
            do {
                _ = try await manager.previewSession(wallet: wallet, access: access)
                XCTFail("The first page was prepared from a replacement wallet")
            } catch WalletsManager.Error.accountSourceChanged {}
            let refreshed = try XCTUnwrap(manager.currentWallet(id: wallet.id))
            XCTAssertFalse(wallet.hasSameAccountSource(as: refreshed))
            XCTAssertEqual(publications.withLock { $0 }, 2)
            do {
                _ = try await manager.previewSession(wallet: wallet, access: access)
                XCTFail("A late retry adopted a new wallet's material")
            } catch WalletsManager.Error.accountSourceChanged {}
            XCTAssertEqual(publications.withLock { $0 }, 2)
            let session = try await manager.previewSession(wallet: refreshed, access: access)
            defer { session.invalidate() }
            let accounts = try await session.previewAccounts(page: 0)
            XCTAssertEqual(accounts.first?.address, refreshed.accounts.first?.address)
        }
    }

    func testPreviewRetainsPublicMetadataChangesButRejectsReplacedSecretMaterial() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let session = try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
        defer { session.invalidate() }

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        object["name"] = "Renamed wallet"
        reader.walletData["wallet"] = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        let accounts = try await session.previewAccounts(page: 0)
        XCTAssertFalse(accounts.isEmpty)

        var crypto = try XCTUnwrap(object["crypto"] as? [String: Any])
        crypto["ciphertext"] = "00"
        object["crypto"] = crypto
        reader.walletData["wallet"] = try JSONSerialization.data(withJSONObject: object)
        do {
            _ = try await session.previewAccounts(page: 1)
            XCTFail("A preview retained a replaced secret source")
        } catch is CancellationError {}
        let refreshed = try XCTUnwrap(manager.currentWallet(id: wallet.id))
        XCTAssertFalse(refreshed.hasSameAccountSource(as: wallet))
    }

    func testPagingRefreshesOnlyConfirmedWalletRemoval() async throws {
        enum Event: CaseIterable { case removed, removalWithFailedReload, unavailable, locked, cancelled }
        for event in Event.allCases {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            var publications = 0
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), publishLocalChange: { publications += 1 })
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let access = manager.accessForTesting()
            let session = try await manager.previewSession(wallet: wallet, access: access)
            defer { session.invalidate() }
            _ = try await session.previewAccounts(page: 0)
            reader.attributes = []
            reader.walletData = [:]
            if event == .removalWithFailedReload { reader.attributesStatus = errSecIO }
            if event == .unavailable { reader.walletReadStatuses[wallet.id] = errSecIO }
            if event == .locked { access.invalidate() }
            let page = Task {
                if event == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                return try await session.previewAccounts(page: 1)
            }
            do {
                _ = try await page.value
                XCTFail("Returned an unavailable page")
            } catch is CancellationError {}
            XCTAssertEqual(manager.wallets.isEmpty, event == .removed)
            XCTAssertEqual(publications, event == .removed ? 2 : 1)
            if event == .removalWithFailedReload {
                XCTAssertEqual(manager.loadState, .failed(.unavailable))
                XCTAssertFalse(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet))
            }
            if event == .unavailable { XCTAssertEqual(session.status, .unavailable) }
        }
    }

    func testAccessInvalidationRetiresPreviewSeedBeforeAnotherPage() async throws {
        let authorityID = UUID()
        let access = walletAccessForTesting(authorityID: authorityID)
        let wallet = try testHDWallet()
        let session = WalletPreviewSession(wallet: wallet, access: access, authorityID: authorityID)

        access.invalidate()

        XCTAssertNil(wallet.ethereumPreviewAccounts(accountRange: 0..<1))
        do {
            _ = try await session.previewAccounts(page: 0)
            XCTFail("An invalidated access session retained preview access")
        } catch is CancellationError {}
    }

    func testExternalSourceChangesRetireIdlePreviewsWithoutAnotherPageRequest() async throws {
        for change in 0..<3 {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            await assertWalletReload(manager)
            let session = try await manager.previewSession(wallet: try XCTUnwrap(manager.wallets.first), access: manager.accessForTesting())
            XCTAssertTrue(session.isActive)

            switch change {
            case 0: reader.walletData["wallet"] = nil
            case 1: reader.walletData["wallet"] = Vectors.walletCoreJSONPrivateKeyFixture
            default: reader.passwordData = Data("replacement".utf8)
            }
            await manager.handleExternalWalletStoreChange().value

            XCTAssertFalse(session.isActive)
        }
    }

    func testTransientPreviewRecheckFailureRetiresTheSeedButAllowsFreshPreview() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let untilFailure = Mutex(0)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
               untilFailure.withLock({ count in
                   guard count > 0 else { return false }
                   count -= 1
                   return count == 0
               }) { return errSecIO }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let access = manager.accessForTesting()
        let session = try await manager.previewSession(wallet: wallet, access: access)
        let original = try await session.previewAccounts(page: 0)
        untilFailure.withLock { $0 = 2 }
        await assertWalletReload(manager)
        XCTAssertEqual(session.status, .unavailable)
        do {
            _ = try await session.previewAccounts(page: 0)
            XCTFail("The failed source check left the old preview active")
        } catch is CancellationError {}
        let fresh = try await manager.previewSession(wallet: wallet, access: access)
        defer { fresh.invalidate() }
        let recovered = try await fresh.previewAccounts(page: 0)
        XCTAssertEqual(recovered, original)
    }

    func testReloadRetriesOnlyWhenPreviewContradictsTheInventory() async throws {
        enum Change: CaseIterable, Sendable { case alreadyReplaced, replaced, removed, removedWithFailedRetry }
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for change in Change.allCases {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let inventoryReads = Mutex(0)
            let changeAfterRead = Mutex(false)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                let status = reader.copyMatching(query, result)
                let query = query as NSDictionary
                if query[kSecReturnAttributes as String] as? Bool == true {
                    inventoryReads.withLock { $0 += 1 }
                }
                if query[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
                   changeAfterRead.withLock({ value in defer { value = false }; return value }) {
                    if change == .replaced {
                        reader.walletData["wallet"] = replacement
                    } else {
                        reader.walletData = [:]
                        reader.attributes = []
                        if change == .removedWithFailedRetry { reader.attributesStatus = errSecIO }
                    }
                }
                return status
            }))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            let session = try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
            inventoryReads.withLock { $0 = 0 }
            if change == .alreadyReplaced { reader.walletData[wallet.id] = replacement }
            else { changeAfterRead.withLock { $0 = true } }

            await assertWalletReload(manager, succeeds: change != .removedWithFailedRetry)

            XCTAssertEqual(session.status, .invalidated)
            XCTAssertEqual(inventoryReads.withLock { $0 }, change == .alreadyReplaced ? 1 : 2)
            XCTAssertFalse(manager.canUsePublicAccount(account, wallet: wallet))
            switch change {
            case .alreadyReplaced, .replaced:
                let current = try XCTUnwrap(manager.currentWallet(id: wallet.id))
                XCTAssertFalse(current.hasSameAccountSource(as: wallet))
            case .removed: XCTAssertTrue(manager.wallets.isEmpty)
            case .removedWithFailedRetry: XCTAssertEqual(manager.loadState, .failed(.unavailable))
            }
        }
    }

    func testRecoveryReloadRetriesOnlyWhenPreviewContradictsRecoverableWallets() async throws {
        enum Change: CaseIterable, Sendable { case alreadyReplaced, replaced, removed, unavailable }
        let replacement = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: Vectors.abandonMnemonic,
            name: "", password: Vectors.walletCoreJSONMnemonicPassword, coin: .ethereum)?.exportJSON())
        for change in Change.allCases {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet"), reader.walletAttributes(id: "sibling")]
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON, "sibling": Vectors.ownedMnemonicWalletJSON]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let changeAfterRead = Mutex(false)
            let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
                let status = reader.copyMatching(query, result)
                if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
                   changeAfterRead.withLock({ value in defer { value = false }; return value }) {
                    switch change {
                    case .removed:
                        reader.walletData["wallet"] = nil
                        reader.attributes = [reader.walletAttributes(id: "corrupt"), reader.walletAttributes(id: "sibling")]
                    case .unavailable: reader.walletReadStatuses["wallet"] = errSecIO
                    case .alreadyReplaced, .replaced: reader.walletData["wallet"] = replacement
                    }
                }
                return status
            }))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
            let sibling = try XCTUnwrap(manager.currentWallet(id: "sibling"))
            let session = try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
            let revision = manager.repository.validity.snapshot.revision
            reader.attributes.append(reader.walletAttributes(id: "corrupt"))
            reader.walletData["corrupt"] = Data("invalid".utf8)
            if change == .alreadyReplaced { reader.walletData[wallet.id] = replacement }
            else { changeAfterRead.withLock { $0 = true } }

            await assertWalletReload(manager, succeeds: false)

            let contradicted = change == .removed || change == .replaced
            XCTAssertEqual(manager.repository.validity.snapshot.revision, revision + (contradicted ? 2 : 1))
            XCTAssertEqual(manager.loadState, .failed(.corrupt))
            XCTAssertEqual(session.status, change == .unavailable ? .unavailable : .invalidated)
            XCTAssertEqual(manager.walletsForDisplay.map(\.id), change == .removed ? ["sibling"] : ["sibling", "wallet"])
            XCTAssertTrue(manager.canUsePublicAccount(try XCTUnwrap(sibling.accounts.first), wallet: sibling))
            XCTAssertEqual(manager.canUsePublicAccount(try XCTUnwrap(wallet.accounts.first), wallet: wallet), change == .unavailable)
        }
    }

    func testFailedInventoryReadBlocksCachedActionsOnlyWhenPreviewConfirmsRemoval() async throws {
        for removed in [false, true] {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "wallet")]
            reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
            reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            await assertWalletReload(manager)
            let wallet = try XCTUnwrap(manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            let session = try await manager.previewSession(wallet: wallet, access: manager.accessForTesting())
            defer { session.invalidate() }
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))

            reader.attributesStatus = errSecIO
            if removed { reader.walletData[wallet.id] = nil }
            else { reader.walletReadStatuses[wallet.id] = errSecIO }
            await assertWalletReload(manager, succeeds: false)

            XCTAssertEqual(manager.loadState, .failed(.unavailable))
            XCTAssertEqual(session.status, removed ? .invalidated : .unavailable)
            XCTAssertEqual(manager.canUsePublicAccount(account, wallet: wallet), !removed)
            reader.attributesStatus = errSecSuccess
            reader.walletReadStatuses = [:]
            reader.walletData[wallet.id] = Vectors.ownedMnemonicWalletJSON
            await assertWalletReload(manager)
            XCTAssertTrue(manager.canUsePublicAccount(account, wallet: wallet))
        }
    }

    func testExternalPublicMetadataChangePreservesIdlePreviewAndRegistryIsWeak() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        var session: WalletPreviewSession? = try await manager.previewSession(
            wallet: try XCTUnwrap(manager.wallets.first), access: manager.accessForTesting()
        )
        weak var releasedSession = session
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Vectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        object["name"] = "Changed public name"
        reader.walletData["wallet"] = try JSONSerialization.data(withJSONObject: object)

        await manager.handleExternalWalletStoreChange().value

        XCTAssertTrue(try XCTUnwrap(session).isActive)
        session = nil
        XCTAssertNil(releasedSession)
    }

    func testPreviewRejectsExpiredAccess() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONMnemonicFixture]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let now = Mutex(ContinuousClock.now)
        let access = walletAccessForTesting(authorityID: manager.authorityID, clock: { now.withLock { $0 } })
        let session = try await manager.previewSession(wallet: try XCTUnwrap(manager.wallets.first), access: access)
        now.withLock { $0 += .seconds(15 * 60) }

        do {
            _ = try await session.previewAccounts(page: 0)
            XCTFail("Expired access permitted preview derivation")
        } catch is CancellationError {}
    }

    func testPreviewSessionInvalidationIsSynchronousAndRejectsEveryLaterPage() async throws {
        let derivations = Mutex(0)
        let session = WalletPreviewSession(wallet: try testHDWallet(), deriveAccounts: { _, _ in
            derivations.withLock { $0 += 1 }
            return []
        })
        let retained = session

        session.invalidate()
        retained.invalidate()
        for page in [0, 1] {
            do {
                _ = try await retained.previewAccounts(page: page)
                XCTFail("Retired preview session returned accounts")
            } catch is CancellationError {
            }
        }

        XCTAssertEqual(derivations.withLock { $0 }, 0)
    }

    func testPreviewSessionDiscardsDerivationCompletedAfterInvalidationOrCancellation() async throws {
        for invalidatesSession in [false, true] {
            let entered = expectation(description: "Preview derivation started")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let derivations = Mutex(0)
            let session = WalletPreviewSession(wallet: try testHDWallet(), deriveAccounts: { wallet, _ in
                let first = derivations.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    entered.fulfill()
                    release.wait()
                }
                guard let accounts = wallet.ethereumPreviewAccounts(accountRange: 0..<1) else {
                    throw PreviewTestError.failed
                }
                return accounts
            })
            let page = Task { try await session.previewAccounts(page: 0) }
            await fulfillment(of: [entered], timeout: 2)

            if invalidatesSession { session.invalidate() }
            else { page.cancel() }
            release.signal()
            do {
                _ = try await page.value
                XCTFail("Retired preview work returned accounts")
            } catch is CancellationError {
            }

            if invalidatesSession {
                do {
                    _ = try await session.previewAccounts(page: 1)
                    XCTFail("Invalidated session started another derivation")
                } catch is CancellationError {
                }
                XCTAssertEqual(derivations.withLock { $0 }, 1)
            } else {
                let accounts = try await session.previewAccounts(page: 0)
                XCTAssertEqual(accounts.first?.address, Vectors.abandonEthereumHDVectors[0].address)
                XCTAssertEqual(derivations.withLock { $0 }, 2)
            }
        }
    }

    func testSourceIdentityChecksFullWalletBytesBeforeReadingCredentials() throws {
        let reader = KeychainCopyMatchingStub()
        let data = Vectors.walletCoreJSONPrivateKeyFixture
        let password = Vectors.walletCoreJSONPrivateKeyPassword
        reader.walletData = ["wallet": data]
        reader.passwordData = password
        let repository = WalletRepository(keychain: Keychain(copyMatching: reader.copyMatching))
        let identity = WalletRepository.Source(walletID: "wallet", data: data, password: password).identity
        XCTAssertTrue(try repository.sourceIsCurrent(identity))
        let passwordReads = reader.passwordReadCount

        reader.walletData["wallet"] = data + Data([32])
        XCTAssertNotNil(WalletStoredKey.importJSON(json: try XCTUnwrap(reader.walletData["wallet"])))
        XCTAssertFalse(try repository.sourceIsCurrent(identity))
        XCTAssertEqual(reader.passwordReadCount, passwordReads)
        reader.walletData["wallet"] = nil
        XCTAssertFalse(try repository.sourceIsCurrent(identity))
        XCTAssertEqual(reader.passwordReadCount, passwordReads)
        reader.walletReadStatuses["wallet"] = errSecInteractionNotAllowed
        XCTAssertThrowsError(try repository.sourceIsCurrent(identity)) { error in
            guard case WalletCredentialError.failedToRead(errSecInteractionNotAllowed) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(reader.passwordReadCount, passwordReads)
    }

    func testSourceIdentityUsesNormalizedCredentialsAndPreservesReadFailures() throws {
        let reader = KeychainCopyMatchingStub()
        let data = Vectors.walletCoreJSONPrivateKeyFixture
        let password = Vectors.walletCoreJSONPrivateKeyPassword
        reader.walletData = ["wallet": data]
        let unavailable = Mutex(false)
        let repository = WalletRepository(keychain: Keychain(copyMatching: { query, output in
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.password",
               unavailable.withLock({ $0 }) { return errSecInteractionNotAllowed }
            return reader.copyMatching(query, output)
        }))
        let identity = WalletRepository.Source(walletID: "wallet", data: data, password: password).identity

        reader.passwordData = Data([0xef, 0xbb, 0xbf]) + password
        XCTAssertTrue(try repository.sourceIsCurrent(identity))
        reader.passwordData = Data([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf]) + password
        XCTAssertFalse(try repository.sourceIsCurrent(identity))
        reader.passwordData = Data("replacement".utf8)
        XCTAssertFalse(try repository.sourceIsCurrent(identity))
        reader.passwordData = nil
        XCTAssertFalse(try repository.sourceIsCurrent(identity))
        unavailable.withLock { $0 = true }
        XCTAssertThrowsError(try repository.sourceIsCurrent(identity)) { error in
            guard case WalletCredentialError.failedToRead(errSecInteractionNotAllowed) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testReviewCatalogPreservesAccountMetadataAndSurvivesSourceReload() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [
            reader.walletAttributes(id: "wallet-a"),
            reader.walletAttributes(id: "wallet-b"),
        ]
        reader.walletData = [
            "wallet-a": Vectors.walletCoreJSONMnemonicFixture,
            "wallet-b": Vectors.walletCoreJSONPrivateKeyFixture,
        ]
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let originalAccounts = manager.wallets.flatMap { wallet in
            wallet.accounts.map { SpecificWalletAccount(walletId: wallet.id, account: $0) }
        }
        let catalog = try XCTUnwrap(manager.reviewCatalog())
        XCTAssertEqual(catalog.orderedAccounts, originalAccounts)
        XCTAssertEqual(catalog.orderedAccounts.map(\.walletId), ["wallet-a", "wallet-b"])
        XCTAssertNil(catalog.identity.generation)
        let persistedCatalog = try JSONDecoder().decode(
            WalletAccountCatalog.self,
            from: catalog.identity.catalogData
        )
        XCTAssertEqual(persistedCatalog.accounts.map(\.normalizedAddress), originalAccounts.map {
            $0.account.coin.normalizedAddress($0.account.address)
        })

        reader.attributes = []
        await assertWalletReload(manager)
        let emptyCatalog = try XCTUnwrap(manager.reviewCatalog())
        XCTAssertTrue(emptyCatalog.orderedAccounts.isEmpty)
        XCTAssertNotEqual(emptyCatalog.identity, catalog.identity)
        XCTAssertEqual(catalog.orderedAccounts, originalAccounts)
    }

    func testEthereumPreviewReturnsPageOfAccounts() async throws {
        let accounts = try WalletAccountDerivation.previewAccounts(hdWallet: testHDWallet(), page: 0, coin: .ethereum)

        XCTAssertEqual(accounts.count, 11)
        XCTAssertTrue(accounts.allSatisfy { $0.coin == .ethereum })
        XCTAssertTrue(accounts.allSatisfy { !$0.address.isEmpty })
        XCTAssertTrue(accounts.allSatisfy { $0.extendedPublicKey == Vectors.abandonEthereumExtendedPublicKey })

        for accountIndex in 0...10 {
            let vector = try XCTUnwrap(Vectors.abandonEthereumHDVectors.first { $0.index == accountIndex })
            assertPreviewAccount(accounts[accountIndex],
                                 matches: vector,
                                 coin: .ethereum,
                                 derivation: .custom,
                                 extendedPublicKey: Vectors.abandonEthereumExtendedPublicKey)
        }
    }

    func testEthereumPreviewReturnsNextPageOfAccounts() async throws {
        let accounts = try WalletAccountDerivation.previewAccounts(hdWallet: testHDWallet(), page: 1, coin: .ethereum)

        XCTAssertEqual(accounts.count, 11)
        XCTAssertTrue(accounts.allSatisfy { $0.coin == .ethereum })
        XCTAssertTrue(accounts.allSatisfy { $0.extendedPublicKey == Vectors.abandonEthereumExtendedPublicKey })
        XCTAssertEqual(accounts.map { $0.previewDerivationIndex }, Array(11...21))

        for accountIndex in 11...21 {
            let vector = try XCTUnwrap(Vectors.abandonEthereumHDVectors.first { $0.index == accountIndex })
            assertPreviewAccount(accounts[accountIndex - 11],
                                 matches: vector,
                                 coin: .ethereum,
                                 derivation: .custom,
                                 extendedPublicKey: Vectors.abandonEthereumExtendedPublicKey)
        }
    }

    func testSolanaPreviewReturnsPageOfAccounts() async throws {
        let accounts = try WalletAccountDerivation.previewAccounts(hdWallet: testHDWallet(), page: 0, coin: .solana)

        XCTAssertEqual(accounts.count, 11)
        XCTAssertTrue(accounts.allSatisfy { $0.coin == .solana })
        XCTAssertTrue(accounts.allSatisfy { $0.extendedPublicKey.isEmpty })
        XCTAssertEqual(accounts[0].derivation, .solanaSolana)
        XCTAssertEqual(accounts[0].derivationPath, "m/44'/501'/0'/0'")
        XCTAssertEqual(accounts[1].derivation, .custom)
        XCTAssertEqual(accounts[1].derivationPath, "m/44'/501'/1'/0'")

        for accountIndex in 0...10 {
            let vector = try XCTUnwrap(Vectors.abandonSolanaHDVectors.first { $0.index == accountIndex })
            assertPreviewAccount(accounts[accountIndex],
                                 matches: vector,
                                 coin: .solana,
                                 derivation: vector.index == 0 ? .solanaSolana : .custom,
                                 extendedPublicKey: "")
        }
    }

    func testSolanaPreviewReturnsNextPageOfAccounts() async throws {
        let accounts = try WalletAccountDerivation.previewAccounts(hdWallet: testHDWallet(), page: 1, coin: .solana)

        XCTAssertEqual(accounts.count, 11)
        XCTAssertTrue(accounts.allSatisfy { $0.coin == .solana })
        XCTAssertTrue(accounts.allSatisfy { $0.extendedPublicKey.isEmpty })
        XCTAssertTrue(accounts.allSatisfy { $0.derivation == .custom })
        XCTAssertEqual(accounts.map { $0.previewDerivationIndex }, Array(11...21))

        for accountIndex in 11...21 {
            let vector = try XCTUnwrap(Vectors.abandonSolanaHDVectors.first { $0.index == accountIndex })
            assertPreviewAccount(accounts[accountIndex - 11],
                                 matches: vector,
                                 coin: .solana,
                                 derivation: .custom,
                                 extendedPublicKey: "")
        }
    }

    func testPreviewRejectsOutOfRangePagesWithoutTrapping() async throws {
        let hdWallet = try testHDWallet()

        for coin in [WalletCoin.ethereum, .solana] {
            assertPreviewRejectsPage(-1, coin: coin, hdWallet: hdWallet)
            assertPreviewRejectsPage(Int.max, coin: coin, hdWallet: hdWallet)
        }
    }

    func testMulticoinPreviewReturnsInterleavedPageOfAccounts() async throws {
        let accounts = try WalletAccountDerivation.previewAccounts(hdWallet: testHDWallet(), page: 0, coin: nil)
        let ethereumIndexTen = try XCTUnwrap(Vectors.abandonEthereumHDVectors.first { $0.index == 10 })
        let solanaIndexTen = try XCTUnwrap(Vectors.abandonSolanaHDVectors.first { $0.index == 10 })

        XCTAssertEqual(accounts.count, 22)
        XCTAssertEqual(accounts.filter { $0.coin == .ethereum }.count, 11)
        XCTAssertEqual(accounts.filter { $0.coin == .solana }.count, 11)
        XCTAssertTrue(accounts.allSatisfy { !$0.address.isEmpty })
        XCTAssertEqual(accounts[0].coin, .ethereum)
        XCTAssertEqual(accounts[0].derivationPath, WalletCrypto.bip44DerivationPath(coin: .ethereum, account: 0, change: 0, address: 0))
        XCTAssertEqual(accounts[0].address, Vectors.abandonEthereumHDVectors[0].address)
        XCTAssertEqual(accounts[0].publicKey, Vectors.abandonEthereumHDVectors[0].publicKey)
        XCTAssertEqual(accounts[1].coin, .solana)
        XCTAssertEqual(accounts[1].derivationPath, "m/44'/501'/0'/0'")
        XCTAssertEqual(accounts[1].address, Vectors.abandonSolanaHDVectors[0].address)
        XCTAssertEqual(accounts[1].publicKey, Vectors.abandonSolanaHDVectors[0].publicKey)
        XCTAssertEqual(accounts[2].coin, .ethereum)
        XCTAssertEqual(accounts[2].derivationPath, WalletCrypto.bip44DerivationPath(coin: .ethereum, account: 0, change: 0, address: 1))
        XCTAssertEqual(accounts[2].address, Vectors.abandonEthereumHDVectors[1].address)
        XCTAssertEqual(accounts[2].publicKey, Vectors.abandonEthereumHDVectors[1].publicKey)
        XCTAssertEqual(accounts[3].coin, .solana)
        XCTAssertEqual(accounts[3].derivationPath, "m/44'/501'/1'/0'")
        XCTAssertEqual(accounts[3].address, Vectors.abandonSolanaHDVectors[1].address)
        XCTAssertEqual(accounts[3].publicKey, Vectors.abandonSolanaHDVectors[1].publicKey)
        XCTAssertEqual(accounts[20].address, ethereumIndexTen.address)
        XCTAssertEqual(accounts[21].address, solanaIndexTen.address)
        XCTAssertEqual(accounts.prefix(6).map { $0.previewDerivationIndex }, [0, 0, 1, 1, 2, 2])
    }

    func testMulticoinPreviewCollectorInterleavesSuccessfulCoins() async throws {
        let hdWallet = try testHDWallet()
        let ethereumAccounts = Array(try WalletAccountDerivation.previewAccounts(hdWallet: hdWallet, page: 0, coin: .ethereum).prefix(2))
        let solanaAccounts = Array(try WalletAccountDerivation.previewAccounts(hdWallet: hdWallet, page: 0, coin: .solana).prefix(2))

        let accounts = try WalletAccountDerivation.collectPreviewAccounts(coins: [.ethereum, .solana]) { coin in
            switch coin {
            case .ethereum:
                return ethereumAccounts
            case .solana:
                return solanaAccounts
            }
        }

        XCTAssertEqual(accounts.map { $0.previewAccountKey }, [
            ethereumAccounts[0].previewAccountKey,
            solanaAccounts[0].previewAccountKey,
            ethereumAccounts[1].previewAccountKey,
            solanaAccounts[1].previewAccountKey,
        ])
    }

    func testMulticoinPreviewPreservesSuccessfulCoinsWhenOneFails() async throws {
        let ethereumAccount = WalletAccount(address: "0x0000000000000000000000000000000000000001",
                                      coin: .ethereum,
                                      derivation: .custom,
                                      derivationPath: "m/44'/60'/0'/0/0",
                                      publicKey: "public-key",
                                      extendedPublicKey: "extended-public-key")

        let accounts = try WalletAccountDerivation.collectPreviewAccounts(coins: [.solana, .ethereum]) { coin in
            if coin == .solana {
                throw PreviewTestError.failed
            }

            return [ethereumAccount]
        }

        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts.first?.address, ethereumAccount.address)
    }

    func testMulticoinPreviewRethrowsWhenAllCoinsFail() async throws {
        XCTAssertThrowsError(try WalletAccountDerivation.collectPreviewAccounts(coins: [.solana]) { _ in
            throw PreviewTestError.failed
        })
    }

    func testReviewCatalogLookupPreservesCoinAndAddressNormalization() async throws {
        let key = try XCTUnwrap(
            WalletStoredKey.importJSON(json: Vectors.walletCoreJSONMnemonicFixture)
        )
        let solana = WalletAccount(
            address: Vectors.solanaAddressFromPublicKey,
            coin: .solana,
            derivation: .custom,
            derivationPath: "m/44'/501'/0'",
            publicKey: Vectors.solanaAddressPublicKey,
            extendedPublicKey: ""
        )
        key.addAccountDerivation(
            address: solana.address,
            coin: solana.coin,
            derivation: solana.derivation,
            derivationPath: solana.derivationPath,
            publicKey: solana.publicKey,
            extendedPublicKey: solana.extendedPublicKey
        )
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": try XCTUnwrap(key.exportJSON())]
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching)
        )

        await assertWalletReload(manager)
        let catalog = try XCTUnwrap(manager.reviewCatalog())
        let ethereum = try XCTUnwrap(
            manager.wallets.first?.accounts.first(where: { $0.coin == .ethereum })
        )
        XCTAssertEqual(
            catalog.specificAccount(
                coin: .ethereum,
                address: ethereum.address.uppercased()
            )?.account,
            ethereum
        )
        XCTAssertEqual(
            catalog.specificAccount(coin: .solana, address: solana.address)?.account,
            solana
        )
        XCTAssertNotEqual(solana.address, solana.address.lowercased())
        XCTAssertNil(
            catalog.specificAccount(
                coin: .solana,
                address: solana.address.lowercased()
            )
        )
        XCTAssertNil(
            catalog.specificAccount(coin: .solana, address: ethereum.address)
        )
    }

    func testPrivateKeyExportUsesInjectedPasswordAndRevalidatesSource() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = Vectors.walletCoreJSONPrivateKeyPassword
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching)
        )

        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let readsBeforeExport = reader.passwordReadCount
        let exported = try await exportPrivateKeyForTesting(manager: manager, wallet: wallet, account: account)
        XCTAssertEqual(WalletCrypto.hexData(string: exported), Vectors.walletCoreJSONPrivateKeyData)
        XCTAssertEqual(reader.passwordReadCount - readsBeforeExport, 3)
    }

    func testHealthyRefreshDoesNotAbortPrivateKeyExport() async throws {
        try await assertHealthyRefreshPreservesPreparation(preview: false)
    }

    func testPresentedExportsMatchTheirWalletBytesAndCredential() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let readsOnMainThread = Mutex([Bool]())
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            readsOnMainThread.withLock { $0.append(Thread.isMainThread) }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        var exports = [WalletExportedSecret]()
        defer { exports.forEach { $0.invalidate() } }
        for kind in [WalletSecretExport.mnemonic, .privateKey] {
            let account = kind == .privateKey ? try XCTUnwrap(wallet.accounts.first) : nil
            let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: kind)
            let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
            switch kind {
            case .mnemonic: exports.append(try await manager.exportMnemonic(wallet: wallet, authorization: grant))
            case .privateKey: exports.append(try await manager.exportPrivateKey(wallet: wallet, account: account, authorization: grant))
            }
        }

        reader.attributes.append(reader.walletAttributes(id: "sibling"))
        reader.walletData["sibling"] = Vectors.walletCoreJSONPrivateKeyFixture
        await assertWalletReload(manager)
        readsOnMainThread.withLock { $0.removeAll() }
        for secret in exports {
            let current = try await manager.validateCurrentExport(secret)
            XCTAssertTrue(current)
        }
        let checks = readsOnMainThread.withLock { $0 }
        XCTAssertFalse(checks.isEmpty)
        XCTAssertFalse(checks.contains(true))
        reader.passwordData = Data("replacement".utf8)
        for secret in exports {
            let current = try await manager.validateCurrentExport(secret)
            XCTAssertFalse(current)
        }
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON + Data([32])
        await assertWalletReload(manager)
        XCTAssertEqual(manager.currentWallet(id: "wallet")?.accounts, wallet.accounts)
        for secret in exports {
            let current = try await manager.validateCurrentExport(secret)
            XCTAssertFalse(current)
        }
    }

    func testRecoveredStoreCannotRepublishAnExportIssuedBeforeAnUnpublishedFailure() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
        defer { secret.invalidate() }
        reader.attributesStatus = errSecInteractionNotAllowed
        guard case .failed = await manager.repository.load() else { return XCTFail("Expected a repository failure") }
        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)
        let accepted = try await manager.validateCurrentExport(secret)
        XCTAssertFalse(accepted)
        XCTAssertFalse(secret.withText { _ in XCTFail("Recovered storage exposed an old export") })
    }

    func testHealthyRefreshDoesNotAbortPreviewPreparation() async throws {
        try await assertHealthyRefreshPreservesPreparation(preview: true)
    }

    func testExportValidationRechecksTheSourceWhenARepositoryReadOvertakesIt() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.ownedMnemonicWalletJSON]
        reader.passwordData = Vectors.walletCoreJSONMnemonicPassword
        let afterWalletRead = Mutex<(@Sendable () -> OSStatus)?>(nil)
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            let status = reader.copyMatching(query, result)
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet" {
                let wait = afterWalletRead.withLock { callback in
                    defer { callback = nil }
                    return callback
                }
                if let wait { return wait() }
            }
            return status
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.currentWallet(id: "wallet"))
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: manager.authorityID, credentialIdentity: .init(status: { .current })))
        let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
        defer { secret.invalidate() }

        for (replace, initialReadStatus) in [(false, errSecSuccess), (false, errSecInteractionNotAllowed), (true, errSecSuccess)] {
            let entered = expectation(description: "Validation captured the old wallet bytes")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            afterWalletRead.withLock { callback in
                callback = {
                    entered.fulfill()
                    release.wait()
                    return initialReadStatus
                }
            }
            let validation = Task { try await manager.validateCurrentExport(secret) }
            defer { validation.cancel() }
            guard await XCTWaiter.fulfillment(of: [entered], timeout: 3) == .completed else {
                return XCTFail("Export validation did not read the wallet")
            }
            if replace { reader.walletData["wallet"] = Vectors.ownedMnemonicWalletJSON + Data([32]) }
            guard case .loaded = await manager.repository.load() else { return XCTFail("Expected a healthy catalog read") }
            let reads = reader.walletReadCount
            release.signal()
            let valid = try await validation.value

            XCTAssertEqual(valid, !replace)
            XCTAssertEqual(reader.walletReadCount, reads + 1)
        }
    }

    private func assertHealthyRefreshPreservesPreparation(preview: Bool) async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": preview ? Vectors.walletCoreJSONMnemonicFixture : Vectors.walletCoreJSONPrivateKeyFixture]
        reader.passwordData = preview ? Vectors.walletCoreJSONMnemonicPassword : Vectors.walletCoreJSONPrivateKeyPassword
        let armed = Mutex(false)
        let entered = expectation(description: "Preparation captured access before reading its source")
        let refreshEntered = expectation(description: "Healthy refresh started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.wallet",
               armed.withLock({ value in defer { value = false }; return value }) {
                entered.fulfill()
                release.wait()
            }
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first)
        let access = manager.accessForTesting()
        defer { access.invalidate() }
        let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .privateKey)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        defer { grant.invalidate() }
        armed.withLock { $0 = true }
        let operation = Task { () async throws -> String in
            if preview {
                let session = try await manager.previewSession(wallet: wallet, access: access)
                defer { session.invalidate() }
                let accounts = try await session.previewAccounts(page: 0)
                return try XCTUnwrap(accounts.first).address
            }
            let secret = try await manager.exportPrivateKey(wallet: wallet, authorization: grant)
            defer { secret.invalidate() }
            var text: String?
            secret.withText { text = $0 }
            return try XCTUnwrap(text)
        }
        await fulfillment(of: [entered], timeout: 3)
        let refresh = Task { refreshEntered.fulfill(); return await manager.reloadFromStore() }
        await fulfillment(of: [refreshEntered], timeout: 3)
        XCTAssertEqual(manager.loadState, .ready)
        release.signal()
        let value = try await operation.value
        let loaded = await refresh.value
        XCTAssertTrue(loaded)
        if preview { XCTAssertEqual(value.lowercased(), Vectors.walletCoreJSONMnemonicDerivedEthereumAddress.lowercased()) }
        else { XCTAssertEqual(WalletCrypto.hexData(string: value), Vectors.walletCoreJSONPrivateKeyData) }
    }

    func testKeychainWalletOrderingIsDeterministicForTiedAndMissingDates() async throws {
        let reader = KeychainCopyMatchingStub()
        let earlier = Date(timeIntervalSince1970: 10)
        let tied = Date(timeIntervalSince1970: 20)
        reader.attributes = [
            reader.walletAttributes(id: "missing-b"),
            reader.walletAttributes(id: "tied-b", createdAt: tied),
            reader.walletAttributes(id: "earlier", createdAt: earlier),
            reader.walletAttributes(id: "missing-a"),
            reader.walletAttributes(id: "tied-a", createdAt: tied),
        ]
        let keychain = Keychain(copyMatching: reader.copyMatching)
        let expected = ["earlier", "tied-a", "tied-b", "missing-a", "missing-b"]

        XCTAssertEqual(try keychain.readAllWalletIDs(), expected)
        reader.attributes.reverse()
        XCTAssertEqual(try keychain.readAllWalletIDs(), expected)
    }

    func testWalletReloadPreservesLastGoodStateOnPartialReadFailure() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [
            reader.walletAttributes(id: "wallet-a", createdAt: Date(timeIntervalSince1970: 10)),
            reader.walletAttributes(id: "wallet-b", createdAt: Date(timeIntervalSince1970: 20)),
        ]
        reader.walletData = [
            "wallet-a": Vectors.walletCoreJSONPrivateKeyFixture,
            "wallet-b": Vectors.walletCoreJSONPrivateKeyFixture,
        ]
        let nameStorage = MetadataPreferenceStorage()
        let metadata = WalletsMetadataService(storage: nameStorage)
        var publishedWalletIDs = [[String]]()
        weak var observedManager: WalletsManager?
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching),
            publishLocalChange: {
                publishedWalletIDs.append(observedManager?.wallets.map(\.id) ?? [])
            },
            metadata: metadata
        )
        observedManager = manager

        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-a", "wallet-b"])
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 1)
        XCTAssertEqual(publishedWalletIDs, [["wallet-a", "wallet-b"]])

        reader.walletReadStatuses["wallet-b"] = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-a", "wallet-b"])
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 2)
        XCTAssertEqual(publishedWalletIDs, [["wallet-a", "wallet-b"]])

        reader.walletReadStatuses["wallet-b"] = errSecItemNotFound
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-a", "wallet-b"])
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 3)
        XCTAssertEqual(publishedWalletIDs, [["wallet-a", "wallet-b"]])
    }

    func testWalletReloadRejectsInvalidJSONAndTreatsEmptyStoreAsAvailable() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [
            reader.walletAttributes(id: "valid"),
            reader.walletAttributes(id: "invalid"),
        ]
        reader.walletData = [
            "valid": Vectors.walletCoreJSONPrivateKeyFixture,
            "invalid": Data("not-json".utf8),
        ]
        let nameStorage = MetadataPreferenceStorage()
        let metadata = WalletsMetadataService(storage: nameStorage)
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching),
            metadata: metadata
        )

        await assertWalletReload(manager, succeeds: false)
        XCTAssertTrue(manager.wallets.isEmpty)
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertFalse(manager.hasLoadedSnapshot)
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 1)

        reader.attributesStatus = errSecItemNotFound
        await assertWalletReload(manager)
        XCTAssertTrue(manager.wallets.isEmpty)
        XCTAssertEqual(manager.loadState, .ready)
        XCTAssertTrue(manager.hasLoadedSnapshot)
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 2)
    }

    func testWalletReloadPreservesLastGoodStateWhenEnumerationIsUnavailable() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONPrivateKeyFixture]
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching)
        )

        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])
    }

    func testFailedInitialStartWaitsForExplicitReload() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONPrivateKeyFixture]
        reader.attributesStatus = errSecInteractionNotAllowed
        let nameStorage = MetadataPreferenceStorage()
        let metadata = WalletsMetadataService(storage: nameStorage)
        var localPublicationCount = 0
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching),
            publishLocalChange: { localPublicationCount += 1 },
            metadata: metadata
        )

        let started = await manager.start()
        XCTAssertFalse(started)
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 1)
        XCTAssertEqual(localPublicationCount, 0)

        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)

        XCTAssertEqual(manager.wallets.map(\.id), ["wallet"])
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 2)
        XCTAssertEqual(localPublicationCount, 1)
    }

    func testExternalWalletChangeRetriesOnlyOnNextExplicitEvent() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet-a")]
        reader.walletData = ["wallet-a": Vectors.walletCoreJSONPrivateKeyFixture]
        let nameStorage = MetadataPreferenceStorage()
        let metadata = WalletsMetadataService(storage: nameStorage)
        var localPublicationCount = 0
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: reader.copyMatching),
            publishLocalChange: { localPublicationCount += 1 },
            metadata: metadata
        )

        await assertWalletReload(manager)
        await manager.waitForNamesReload()
        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-a"])

        reader.attributes = [reader.walletAttributes(id: "wallet-b")]
        reader.walletData = ["wallet-b": Vectors.walletCoreJSONPrivateKeyFixture]
        reader.attributesStatus = errSecInteractionNotAllowed
        await manager.handleExternalWalletStoreChange().value

        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-a"])
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 2)
        XCTAssertEqual(localPublicationCount, 1)

        reader.attributesStatus = errSecSuccess
        await manager.handleExternalWalletStoreChange().value

        XCTAssertEqual(manager.wallets.map(\.id), ["wallet-b"])
        await manager.waitForNamesReload()
        XCTAssertEqual(nameStorage.synchronizations, 3)
        XCTAssertEqual(localPublicationCount, 2)
    }

    func testExternalReloadPublishesAppliedStateDespiteLateCancellation() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": Vectors.walletCoreJSONPrivateKeyFixture]
        let entered = expectation(description: "External reload read the changed inventory")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let hold = Mutex(false)
        var localPublicationCount = 0
        let manager = WalletsManager(
            keychain: Keychain(copyMatching: { query, result in
                let status = reader.copyMatching(query, result)
                if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true,
                   hold.withLock({ value in defer { value = false }; return value }) {
                    entered.fulfill()
                    release.wait()
                }
                return status
            }),
            publishLocalChange: { localPublicationCount += 1 }
        )
        await assertWalletReload(manager)
        XCTAssertEqual(manager.wallets.count, 1)
        reader.attributes = []
        hold.withLock { $0 = true }

        let reload = manager.handleExternalWalletStoreChange()
        await fulfillment(of: [entered], timeout: 3)
        reload.cancel()
        release.signal()
        await reload.value

        XCTAssertTrue(manager.wallets.isEmpty)
        XCTAssertEqual(localPublicationCount, 2)
    }

    private func testHDWallet(file: StaticString = #filePath, line: UInt = #line) throws -> WalletHDWallet {
        guard let wallet = WalletHDWallet(mnemonic: mnemonic, passphrase: "") else {
            XCTFail("Expected test mnemonic to create HD wallet", file: file, line: line)
            throw PreviewTestError.failed
        }

        return wallet
    }

    private func assertPreviewRejectsPage(_ page: Int,
                                          coin: WalletCoin,
                                          hdWallet: WalletHDWallet,
                                          file: StaticString = #filePath,
                                          line: UInt = #line) {
        XCTAssertThrowsError(try WalletAccountDerivation.previewAccounts(hdWallet: hdWallet, page: page, coin: coin),
                             file: file,
                             line: line) { error in
            guard case WalletsManager.Error.failedToDeriveAccount = error else {
                XCTFail("Expected failedToDeriveAccount, got \(error)", file: file, line: line)
                return
            }
        }
    }

    private func assertPreviewAccount(_ account: WalletAccount,
                                      matches vector: (index: Int, path: String, privateKey: Data, publicKey: String, address: String),
                                      coin: WalletCoin,
                                      derivation: WalletDerivation,
                                      extendedPublicKey: String,
                                      file: StaticString = #filePath,
                                      line: UInt = #line) {
        XCTAssertEqual(account.address, vector.address, file: file, line: line)
        XCTAssertEqual(account.coin, coin, file: file, line: line)
        XCTAssertEqual(account.derivation, derivation, file: file, line: line)
        XCTAssertEqual(account.derivationPath, vector.path, file: file, line: line)
        XCTAssertEqual(account.publicKey, vector.publicKey, file: file, line: line)
        XCTAssertEqual(account.extendedPublicKey, extendedPublicKey, file: file, line: line)
        XCTAssertEqual(account.previewDerivationIndex, vector.index, file: file, line: line)
    }

}

import Foundation
import Security
import WalletDomain
import XCTest
@testable import WalletAuthority
@testable import Big_Wallet

@MainActor
final class WalletListModelTests: XCTestCase {
    func testEmptyListDistinguishesUnavailableStorageFromAnEmptyWallet() async throws {
        let reader = KeychainCopyMatchingStub()
        let model = try makeModel(reader)
        XCTAssertEqual(model.presentation().content, .loading)
        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(model.wallets, succeeds: false)
        let failed = model.presentation()
        XCTAssertEqual(failed.content, .failedToLoad)
        XCTAssertEqual(failed.status?.message, Strings.failedToLoad)
        XCTAssertTrue(failed.canRetry)

        reader.attributesStatus = errSecSuccess
        var loadingChanges = 0
        model.observe { if $0 == .loading { loadingChanges += 1 } }
        model.retry()
        model.retry()
        XCTAssertEqual(loadingChanges, 1)
        XCTAssertFalse(model.presentation().canRetry)
        XCTAssertEqual(model.presentation().status?.showsProgress, true)
        await expectEventually { loadingChanges == 2 }
        let loaded = model.presentation()
        XCTAssertEqual(loaded.content, .noData)
        XCTAssertNil(loaded.status)
        let creating = model.presentation(creating: true)
        XCTAssertEqual(creating.status?.showsProgress, true)
        XCTAssertFalse(creating.canRetry)
    }

    func testListActionsFollowStoreAndAccountAvailability() async throws {
        let reader = makeReader()
        let model = try makeModel(reader)
        await assertWalletReload(model.wallets)
        let ready = model.presentation()
        let item = try XCTUnwrap(ready.sections.first?.entries.first)
        XCTAssertEqual(ready.content, .hasData)
        XCTAssertNil(ready.status)
        let wallet = item.wallet
        func actions(_ store: WalletListSnapshot, interaction: WalletListModel.Interaction = .enabled, saving: Bool = false) -> WalletListModel.Actions {
            model.actions(for: wallet, account: item.account, in: store, interaction: interaction, savingName: saving)
        }

        let normal = actions(ready.store)
        XCTAssertTrue(normal.canEdit && normal.canRename && normal.canExport && normal.canUseAddress)
        XCTAssertEqual(normal.message(for: item.account), item.account.address)
        XCTAssertEqual(normal.backupTitle, Strings.showPrivateKey)
        XCTAssertEqual(normal.removalTitle, Strings.removeWallet)
        let saving = actions(ready.store, saving: true)
        XCTAssertFalse(saving.canRename)
        XCTAssertTrue(saving.canEdit && saving.canExport && saving.canUseAddress)
        let publicOnly = actions(ready.store, interaction: .publicOnly)
        XCTAssertTrue(publicOnly.canUseAddress)
        XCTAssertFalse(publicOnly.canEdit || publicOnly.canRename || publicOnly.canExport)
        let busy = actions(ready.store, interaction: .disabled)
        XCTAssertFalse(busy.canEdit || busy.canRename || busy.canExport || busy.canUseAddress)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(model.wallets, succeeds: false)
        let cached = model.presentation()
        XCTAssertEqual(cached.content, .hasData)
        XCTAssertTrue(cached.canRetry)
        let restricted = actions(cached.store)
        XCTAssertTrue(restricted.canUseAddress)
        XCTAssertFalse(restricted.canEdit || restricted.canRename || restricted.canExport)

        reader.attributesStatus = errSecSuccess
        reader.attributes.append(reader.walletAttributes(id: "unreadable"))
        reader.walletData["unreadable"] = Data()
        await assertWalletReload(model.wallets, succeeds: false)
        let recovery = model.presentation()
        XCTAssertEqual(recovery.status?.message, Strings.walletRecoveryAvailable)
        XCTAssertTrue(recovery.canRetry)
        XCTAssertEqual(recovery.sections.flatMap(\.entries).count, 1)
        let recovered = actions(recovery.store)
        XCTAssertFalse(recovered.canEdit)
        XCTAssertTrue(recovered.canRename && recovered.canExport && recovered.canUseAddress)

        model.retire()
        let retired = actions(ready.store)
        XCTAssertFalse(retired.canEdit || retired.canRename || retired.canExport || retired.canUseAddress)
    }

    func testModelStopsObservingAndCannotRetryAfterReplacementUnlock() async throws {
        let notifications = NotificationCenter()
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let model = WalletListModel(wallets: manager, access: NativeWalletAccess(fixture.access), notifications: notifications)
        var changes = [WalletListModel.Change]()
        model.observe { changes.append($0) }
        notifications.post(name: .walletDisplayNamesChanged, object: nil)
        notifications.post(name: .walletsLoadStateChanged, object: WalletListServices.testing().wallets)
        notifications.post(name: .walletsLoadStateChanged, object: manager)
        XCTAssertEqual(changes, [.names, .availability])
        XCTAssertTrue(model.presentation().canRetry)

        fixture.access.lock(reason: .background)
        try fixture.unlock()
        reader.attributesStatus = errSecSuccess
        model.retry()
        model.startLoadingIfNeeded()
        notifications.post(name: .walletsChanged, object: nil)
        model.retire()
        notifications.post(name: .walletStoreChanged, object: manager)
        XCTAssertEqual(changes, [.names, .availability])
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
    }

    func testQueuedEditsCannotUseAReplacementAccessGeneration() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let edits = WalletListEdits()
        let original = NativeWalletAccess(fixture.access)
        for edit in [WalletListEdits.Edit.rename, .removal(.wallet)] {
            edits.start(edit, access: original, operation: { _ in
                XCTFail("Retired wallet edit ran")
            }, finish: { _ in XCTFail("Retired edit notified the replacement screen") })
        }
        XCTAssertTrue(edits.isSavingName && edits.hasPendingRemoval)
        fixture.access.lock(reason: .background)
        try fixture.unlock()
        await expectEventually { edits.isEmpty }
    }

    func testBackupWarningAndChallengeUseTheSameWalletAndAccount() async throws {
        let reader = makeReader()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        reader.walletData["wallet"] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        let model = try makeModel(reader)
        await assertWalletReload(model.wallets)
        let wallet = try XCTUnwrap(model.wallets.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        for selected in [nil, account] as [WalletAccount?] {
            let request = WalletBackupRequest(wallet: wallet, account: selected)
            let challenge = try await request.makeChallenge(using: model.wallets)
            defer { challenge.invalidate() }
            guard case .secretExport(let binding) = challenge.purpose else {
                return XCTFail("Expected a backup challenge")
            }
            XCTAssertEqual(binding.walletID, wallet.id)
            XCTAssertEqual(binding.account, selected.map { WalletAccountDescriptor(walletID: wallet.id, account: $0) })
            XCTAssertEqual(binding.kind, selected == nil ? .mnemonic : .privateKey)
            XCTAssertEqual(request.warning, selected == nil ? Strings.secretWordsGiveFullAccess : Strings.privateKeyGivesFullAccess)
            XCTAssertEqual(request.title, selected == nil ? Strings.secretWords : Strings.privateKey)
            XCTAssertEqual(request.reason.title, selected == nil ? Strings.showSecretWords : Strings.showPrivateKey)
        }
    }

    private func makeModel(_ reader: KeychainCopyMatchingStub) throws -> WalletListModel {
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        return WalletListModel(wallets: manager, access: NativeWalletAccess(try unlockedWalletAccessForTesting()))
    }

    private func makeReader() -> KeychainCopyMatchingStub {
        let reader = KeychainCopyMatchingStub()
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyPassword
        reader.attributes = [reader.walletAttributes(id: "wallet")]
        reader.walletData = ["wallet": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        return reader
    }
}

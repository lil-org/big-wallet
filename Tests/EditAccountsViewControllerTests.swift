import WalletDomain
@testable import WalletAuthority
import Security
import Synchronization
import XCTest
#if os(macOS)
import AppKit
#else
import LocalAuthentication
import UIKit
#endif
@testable import Big_Wallet

@MainActor
final class EditAccountsViewControllerTests: XCTestCase {
#if os(macOS)
    func testClickingAPreviewRowOrItsCheckboxChangesOnlyThatAccount() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        host.showWindow()
        let window = try XCTUnwrap(host.windowController.window)
        let preview = try XCTUnwrap(host.controller.previewState)
        guard await expectEventually(timeout: 5, { preview.canEdit && preview.accounts.count >= 2 }) else { return }
        let table = host.controller.tableView
        host.controller.view.layoutSubtreeIfNeeded()
        let original = preview.enabledAccounts
        let row = try XCTUnwrap(preview.accounts.prefix(2).firstIndex { !preview.isEnabled($0) })
        let account = preview.accounts[row]
        let width = table.rect(ofRow: row).width
        try clickAccountRow(row, in: table, window: window, horizontalOffset: width / 2)
        await expectEventually { preview.isEnabled(account) }
        XCTAssertEqual(Set(preview.enabledAccounts), Set(original + [account]))
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
        let checkmark = table.userInterfaceLayoutDirection == .rightToLeft ? 20 : width - 20
        try clickAccountRow(row, in: table, window: window, horizontalOffset: checkmark)
        await expectEventually { !preview.isEnabled(account) }
        XCTAssertEqual(preview.enabledAccounts, original)
        XCTAssertEqual(host.departures, 0)
    }

    func testConflictingStoredAddressesCloseEditorAfterInstallation() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let account = try XCTUnwrap(fixture.manager.wallets.first?.accounts.first)
        let other = WalletAccount(address: "0x" + String(repeating: "1", count: 40), coin: account.coin,
            derivation: account.derivation, derivationPath: account.derivationPath, publicKey: "", extendedPublicKey: "")
        try await fixture.replaceAccounts([account, other])
        let wallet = try XCTUnwrap(fixture.manager.wallets.first)
        XCTAssertEqual(wallet.accounts.count, 2)
        let access = NativeWalletAccess(fixture.accessFixture.access)
        let services = WalletListServices.testing(wallets: fixture.manager)
        let editor = EditAccountsViewController(wallet: wallet, services: services, access: access) {
            AccountsListViewController(access: $0, services: services)
        }
        let window = AccountEditorWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let owner = WalletWindowController(window: window)
        owner.bindAccess(access.controller, unlock: {})
        defer { window.close() }
        window.orderFront(nil)

        owner.installProtectedContent(editor, access: access)

        await expectEventually { owner.contentViewController is AccountsListViewController }
        XCTAssertEqual(window.departures, 1)
        XCTAssertNil(editor.previewState)
    }

    func testPendingEditorCloseCannotReplaceNewerContent() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access,
                                         wallet: WalletSnapshot(id: "removed", isMnemonic: true, accounts: []))
        defer { host.close() }
        let replacement = NSViewController()
        replacement.view = NSView(frame: host.controller.view.bounds)
        host.windowController.installProtectedContent(replacement, access: host.controller.walletAccess)

        host.controller.viewDidAppear()

        XCTAssertTrue(host.windowController.contentViewController === replacement)
        XCTAssertEqual(host.departures, 1)
    }

    func testClosingWindowRetiresPreviewAndSuppressesLateSaveFailure() async throws {
        let entered = expectation(description: "Save reached storage")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fixture = try AccountEditorFixture(beforeUpdate: {
            entered.fulfill()
            release.wait()
            return errSecInteractionNotAllowed
        })
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        host.showWindow()
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.canEdit && state.accounts.contains { !state.isEnabled($0) } }
        let index = try XCTUnwrap(state.accounts.firstIndex { !state.isEnabled($0) })
        state.toggle(at: index)
        host.controller.save()
        await fulfillment(of: [entered], timeout: 5)
        host.closeWindow()
        XCTAssertFalse(state.canEdit, "Closing the editor should retire its decrypted preview session")
        XCTAssertFalse(state.isSaving)
        let lateAlert = expectation(description: "No error modal should open for the closed editor")
        lateAlert.isInverted = true
        let dismissLateAlert = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let modal = NSApp.modalWindow else { return }
                lateAlert.fulfill()
                NSApp.abortModal()
                modal.orderOut(nil)
            }
        }
        RunLoop.main.add(dismissLateAlert, forMode: .modalPanel)
        defer { dismissLateAlert.invalidate() }
        release.signal()
        await fulfillment(of: [lateAlert], timeout: 2)
    }
#endif

    func testSuccessfulStoreReloadPreservesPendingInitialPreview() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let creation = HeldAccountEditorPreviewCreation(heldCall: 1)
        defer { creation.release() }
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access) {
            $0.makePreviewSession = { try await creation.makeSession(manager: $0, wallet: $1, access: $2) }
        }
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await fulfillment(of: [creation.entered], timeout: 5)
        XCTAssertEqual(state.status, .loadingInitial)

        await assertWalletReload(fixture.manager)

        XCTAssertEqual(creation.cancellations, 0)
        XCTAssertEqual(creation.calls, 1)
        XCTAssertEqual(state.status, .loadingInitial)
        creation.release()
        await fulfillment(of: [creation.returned], timeout: 2)
        await expectEventually(timeout: 5) { state.canEdit }
        XCTAssertEqual(host.departures, 0)
        XCTAssertFalse(state.accounts.isEmpty)
        XCTAssertFalse(state.hasChanges)
        XCTAssertTrue(host.controller.previewState?.canSave == true)
        XCTAssertTrue(state.canEdit)
        XCTAssertFalse(state.canRetry)
    }

    func testFirstPageCannotAdoptReplacementMaterialAfterAStoreOutage() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let creation = HeldAccountEditorPreviewCreation(heldCall: 1)
        defer { creation.release() }
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access) {
            $0.makePreviewSession = { try await creation.makeSession(manager: $0, wallet: $1, access: $2) }
        }
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await fulfillment(of: [creation.entered], timeout: 5)
        let original = state.wallet
        fixture.reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(fixture.manager, succeeds: false)
        XCTAssertTrue(state.canRetry)
        XCTAssertTrue(state.accounts.isEmpty)

        let password = SecretBytes(copying: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword)
        defer { password.invalidate() }
        let key = try XCTUnwrap(WalletStoredKey.importHDWallet(mnemonic: WalletCoreProxyTestVectors.abandonMnemonic,
            name: "", password: password, coin: .ethereum))
        let material = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(key.exportJSON())) as? [String: Any])
        var replacement = try XCTUnwrap(JSONSerialization.jsonObject(with: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON) as? [String: Any])
        replacement["crypto"] = try XCTUnwrap(material["crypto"])
        fixture.reader.walletData[original.id] = try JSONSerialization.data(withJSONObject: replacement)
        fixture.reader.attributesStatus = errSecSuccess
        await assertWalletReload(fixture.manager)
        let current = try XCTUnwrap(fixture.manager.currentWallet(id: original.id))
        XCTAssertEqual(current.accounts, original.accounts)
        XCTAssertFalse(current.hasSameAccountSource(as: original))
        XCTAssertEqual(host.departures, 1)
        XCTAssertTrue(state.wallet.hasSameAccountSource(as: original))
        creation.release()
        await fulfillment(of: [creation.returned], timeout: 2)
        XCTAssertEqual(creation.calls, 1)
        XCTAssertFalse(state.canSave)
        XCTAssertFalse(state.canRetry)
    }

    func testFailedAdditionPreflightMakesEveryAffectedEditorRetryable() async throws {
        try await assertFailedEditRestoresPeerDraft(.addition)
    }

    func testFailedRemovalOnlySaveMakesEveryAffectedEditorRetryable() async throws {
        try await assertFailedEditRestoresPeerDraft(.removalOnly)
    }

    func testFailedDirectRemovalMakesEveryAffectedEditorRetryable() async throws {
        try await assertFailedEditRestoresPeerDraft(.directRemoval)
    }

    private enum FailedEdit { case addition, removalOnly, directRemoval }

    private func assertFailedEditRestoresPeerDraft(_ operation: FailedEdit) async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let access = fixture.accessFixture.access
        let first = try AccountEditorHost(manager: fixture.manager, access: access)
        defer { first.close() }
        let second = try AccountEditorHost(manager: fixture.manager, access: access)
        defer { second.close() }
        let editing = try XCTUnwrap(first.controller.previewState)
        let peer = try XCTUnwrap(second.controller.previewState)
        await expectEventually(timeout: 5) { editing.canEdit && peer.canEdit }
        let removed = try XCTUnwrap(editing.wallet.accounts.first)
        if operation == .addition {
            editing.toggle(at: try XCTUnwrap(editing.accounts.firstIndex { !editing.isEnabled($0) }))
        } else {
            editing.toggle(at: try XCTUnwrap(editing.accounts.firstIndex { $0.previewAccountKey == removed.previewAccountKey }))
        }
        peer.toggle(at: try XCTUnwrap(peer.accounts.lastIndex { !peer.isEnabled($0) }))
        let peerDraft = peer.enabledAccounts
        fixture.reader.walletReadStatuses[editing.wallet.id] = errSecIO
        do {
            if operation == .directRemoval {
                try await fixture.manager.update(wallet: editing.wallet, removeAccounts: [removed],
                                                 access: access.requireCurrentAccess())
            } else {
                try await fixture.manager.update(wallet: editing.wallet, enabledAccounts: editing.enabledAccounts,
                                                 access: access.requireCurrentAccess())
            }
            XCTFail("A failed wallet read reached commit")
        } catch WalletCredentialError.failedToRead(errSecIO) {}
        XCTAssertTrue(editing.canRetry)
        XCTAssertTrue(peer.canRetry)
        XCTAssertFalse(peer.canSave)
        XCTAssertEqual(second.departures, 0)
        fixture.reader.walletReadStatuses = [:]
        second.controller.retryPreview()
        await expectEventually(timeout: 5) { peer.canSave }
        XCTAssertEqual(peer.enabledAccounts, peerDraft)
        XCTAssertTrue(editing.canRetry)
    }

    func testVisibleEditorAutomaticallyFillsItsViewportWithSmallPages() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let source = try XCTUnwrap(fixture.manager.wallets.first?.accounts.first)
        let accounts = (0..<32).map { index in
            WalletAccount(address: source.address, coin: source.coin, derivation: .custom,
                derivationPath: "m/44'/60'/0'/0/\(index)", publicKey: source.publicKey,
                extendedPublicKey: source.extendedPublicKey)
        }
        let preview = SmallPageAccountEditorPreview(accounts: accounts)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access) {
            $0.makePreviewSession = { _, _, _ in preview }
        }
        defer { host.close() }
#if os(macOS)
        host.showWindow()
#endif
        let state = try XCTUnwrap(host.controller.previewState)

        await expectEventually(timeout: 5) { state.accounts.count >= 3 }

        XCTAssertEqual(preview.requestedPages, Array(0..<preview.requestedPages.count))
        XCTAssertEqual(state.accounts, Array(accounts.prefix(state.accounts.count)))
        XCTAssertFalse(state.canRetry)
    }

    func testSuccessfulStoreReloadPreservesPendingRecoveryAndDraft() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let creation = HeldAccountEditorPreviewCreation(heldCall: 2)
        defer { creation.release() }
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access) {
            $0.makePreviewSession = { try await creation.makeSession(manager: $0, wallet: $1, access: $2) }
        }
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.canEdit }
        let addedIndex = try XCTUnwrap(state.accounts.firstIndex { !state.isEnabled($0) })
        state.toggle(at: addedIndex)
        let loaded = state.accounts
        let enabled = state.enabledAccounts
        fixture.reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(fixture.manager, succeeds: false)
        fixture.reader.attributesStatus = errSecSuccess
        host.controller.retryPreview()
        await fulfillment(of: [creation.entered], timeout: 5)
        XCTAssertEqual(state.status, .recovering)

        await assertWalletReload(fixture.manager)

        XCTAssertEqual(creation.cancellations, 0)
        XCTAssertEqual(creation.calls, 2)
        XCTAssertEqual(state.status, .recovering)
        creation.release()
        await fulfillment(of: [creation.returned], timeout: 2)
        await expectEventually(timeout: 5) { state.canEdit }
        XCTAssertEqual(host.departures, 0)
        XCTAssertEqual(state.accounts, loaded)
        XCTAssertEqual(state.enabledAccounts, enabled)
        XCTAssertTrue(state.hasChanges)
        XCTAssertTrue(host.controller.previewState?.canSave == true)
        XCTAssertNotEqual(host.controller.previewState?.loadPresentation, .failed)
        XCTAssertTrue(state.canEdit)
        XCTAssertFalse(state.canRetry)
        XCTAssertEqual(state.enabledAccounts, enabled)
    }

    func testStorageFailureKeepsDraftReadOnlyUntilRetrySucceeds() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.canEdit }
        let addedIndex = try XCTUnwrap(state.accounts.firstIndex { !state.isEnabled($0) })
        state.toggle(at: addedIndex)
        let loaded = state.accounts
        let enabled = state.enabledAccounts
        fixture.reader.attributesStatus = errSecInteractionNotAllowed

        let loadedStore = await fixture.manager.reloadFromStore()

        XCTAssertFalse(loadedStore)
        XCTAssertEqual(host.departures, 0)
        XCTAssertEqual(state.accounts, loaded)
        XCTAssertEqual(state.enabledAccounts, enabled)
        XCTAssertFalse(state.canEdit)
        XCTAssertFalse(host.controller.previewState?.canSave == true)
        XCTAssertTrue(host.controller.previewState?.canRetry == true)
        XCTAssertEqual(host.controller.previewState?.loadPresentation, .failed)
        host.controller.save()
        state.toggle(at: addedIndex)
        XCTAssertEqual(state.enabledAccounts, enabled)

        fixture.reader.attributesStatus = errSecSuccess
        host.controller.retryPreview()

        await expectEventually(timeout: 5) { fixture.manager.isStoreReady && state.canEdit }
        XCTAssertEqual(host.departures, 0)
        XCTAssertEqual(state.accounts, loaded)
        XCTAssertEqual(state.enabledAccounts, enabled)
        XCTAssertTrue(host.controller.previewState?.canSave == true)
        XCTAssertNotEqual(host.controller.previewState?.loadPresentation, .failed)
    }

    func testWalletRemovedBeforeOpeningEditorRefreshesWalletListAndClosesEditor() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        fixture.reader.attributes = []
        fixture.reader.walletData = [:]
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)

        await expectEventually(timeout: 5) { host.departures == 1 }

        XCTAssertTrue(fixture.manager.isStoreReady)
        XCTAssertTrue(fixture.manager.wallets.isEmpty)
        XCTAssertFalse(state.canRetry)
        XCTAssertFalse(state.canEdit)
        XCTAssertTrue(fixture.accessFixture.access.validateCurrentAccess())
    }

    func testConfirmedWalletRemovalClosesTheEditorEvenWhenInventoryRefreshFails() async throws {
        enum Detection: CaseIterable { case opening, paging, reload }
        for detection in Detection.allCases {
            let fixture = try AccountEditorFixture()
            addTeardownBlock { try await fixture.tearDown() }
            await assertWalletReload(fixture.manager)
            func removeWallet() {
                fixture.reader.walletData = [:]
                fixture.reader.attributesStatus = errSecIO
            }
            if detection == .opening { removeWallet() }
            let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
            defer { host.close() }
            let state = try XCTUnwrap(host.controller.previewState)
            if detection != .opening {
                await expectEventually(timeout: 5) { state.canEdit }
                removeWallet()
                if detection == .reload { await assertWalletReload(fixture.manager, succeeds: false) }
            }
            await expectEventually(timeout: 5) {
                if detection == .paging { state.requestPaging { true } }
                return host.departures == 1
            }
            XCTAssertEqual(fixture.manager.loadState, .failed(.unavailable))
            XCTAssertFalse(state.canRetry)
            XCTAssertFalse(state.canSave)
            XCTAssertTrue(fixture.accessFixture.access.validateCurrentAccess())
        }
    }

    func testInitialPreviewFailureShowsRetryWithoutClosingTheEditor() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        fixture.reader.passwordData = nil
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.canRetry }
        XCTAssertEqual(host.departures, 0)
        XCTAssertTrue(state.accounts.isEmpty)
        XCTAssertFalse(host.controller.previewState?.canSave == true)
        XCTAssertTrue(host.controller.previewState?.canRetry == true)
        XCTAssertEqual(host.controller.previewState?.loadPresentation, .failed)

        fixture.reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        host.controller.retryPreview()

        await expectEventually(timeout: 5) { state.canEdit }
        XCTAssertEqual(host.departures, 0)
        XCTAssertFalse(state.accounts.isEmpty)
        XCTAssertFalse(state.hasChanges)
        XCTAssertTrue(host.controller.previewState?.canSave == true)
    }

    func testCancelRemainsAvailableAfterStorageFailure() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.canEdit }
        fixture.reader.attributesStatus = errSecInteractionNotAllowed
        let loaded = await fixture.manager.reloadFromStore()
        XCTAssertFalse(loaded)
        XCTAssertFalse(host.controller.previewState?.canSave == true)
#if os(macOS)
        XCTAssertTrue(host.controller.previewState?.isSaving == false)
#else
        XCTAssertTrue(host.controller.navigationItem.leftBarButtonItem?.isEnabled == true)
#endif
        host.close()
        XCTAssertEqual(host.departures, 1)
        XCTAssertFalse(state.canRetry)
    }

    func testWalletNotificationsRebaseTheOpenEditorAndStopAfterDeletion() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.accounts.count >= 4 }
        let original = state.wallet.accounts
        let available = state.accounts.filter { !original.map(\.previewAccountKey).contains($0.previewAccountKey) }
        let local = try XCTUnwrap(available.first)
        let external = try XCTUnwrap(available.dropFirst().first)
        let localIndex = try XCTUnwrap(state.accounts.firstIndex { $0.previewAccountKey == local.previewAccountKey })
        state.toggle(at: localIndex)
        let loadedAccounts = state.accounts

        try await fixture.replaceAccounts(original + [external])

        XCTAssertEqual(host.departures, 0)
        XCTAssertEqual(Array(state.accounts.prefix(loadedAccounts.count)), loadedAccounts)
        XCTAssertTrue(state.isEnabled(local))
        XCTAssertTrue(state.isEnabled(external))
        XCTAssertTrue(state.hasChanges)
        XCTAssertTrue(host.controller.previewState?.canSave == true)
        XCTAssertEqual(Set(state.enabledAccounts.map(\.previewAccountKey)), Set((original + [local, external]).map(\.previewAccountKey)))

        fixture.reader.attributes = []
        fixture.reader.walletData = [:]
        await assertWalletReload(fixture.manager)
        XCTAssertEqual(host.departures, 1)
        let retiredAccounts = state.wallet.accounts
        try await fixture.replaceAccounts([local])
        XCTAssertEqual(host.departures, 1)
        XCTAssertEqual(state.wallet.accounts, retiredAccounts)
    }

    func testOwnSaveNotificationDoesNotCancelTheSaveOrLeaveTheEditorEarly() async throws {
        weak var observedHost: AccountEditorHost?
        var departuresDuringPublication = [Int]()
        var cancellationDuringPublication = [Bool]()
        var savingDuringPublication = [Bool]()
        var saveEnabledDuringPublication = [Bool]()
        let fixture = try AccountEditorFixture(postMutation: {
            NotificationCenter.default.post(name: .walletsChanged, object: nil)
            guard let controller = observedHost?.controller else { return XCTFail("Missing editor during save") }
#if os(macOS)
            XCTAssertFalse(controller.previewState?.isSaving == false)
            controller.cancelEditing()
#else
            XCTAssertTrue(controller.navigationController?.isModalInPresentation == true)
            guard let cancel = controller.navigationItem.leftBarButtonItem, let action = cancel.action else {
                return XCTFail("Missing Cancel action")
            }
            XCTAssertFalse(cancel.isEnabled)
            _ = controller.perform(action)
#endif
            departuresDuringPublication.append(observedHost?.departures ?? -1)
            cancellationDuringPublication.append(Task.isCancelled)
            savingDuringPublication.append(controller.previewState?.isSaving == true)
            saveEnabledDuringPublication.append(controller.previewState?.canSave == true)
        })
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        observedHost = host
        defer { host.close() }
#if os(iOS) || os(visionOS)
        let navigation = host.controller.inNavigationController
#endif
        let state = try XCTUnwrap(host.controller.previewState)
        await expectEventually(timeout: 5) { state.accounts.count >= 4 }
        let original = state.wallet.accounts
        let added = try XCTUnwrap(state.accounts.first { !state.isEnabled($0) })
        let index = try XCTUnwrap(state.accounts.firstIndex { $0.previewAccountKey == added.previewAccountKey })
        state.toggle(at: index)

        host.controller.save()

        await expectEventually(timeout: 5) { host.departures == 1 }
#if os(iOS) || os(visionOS)
        XCTAssertFalse(navigation.isModalInPresentation)
#endif
        XCTAssertEqual(departuresDuringPublication, [0])
        XCTAssertEqual(cancellationDuringPublication, [false])
        XCTAssertEqual(savingDuringPublication, [true])
        XCTAssertEqual(saveEnabledDuringPublication, [false])
        try fixture.verifySourceMutation()
        XCTAssertEqual(Set(fixture.manager.wallets[0].accounts.map(\.previewAccountKey)), Set((original + [added]).map(\.previewAccountKey)))
        XCTAssertFalse(state.hasChanges)
        let savedAccounts = state.wallet.accounts
        try await fixture.replaceAccounts(original)
        XCTAssertEqual(host.departures, 1)
        XCTAssertEqual(state.wallet.accounts, savedAccounts)
    }

#if os(iOS) || os(visionOS)
    func testPendingViewportLayoutSurvivesAnOverlappingSuccessfulStoreReload() async throws {
        let holdRead = Mutex(false)
        let storeRead = expectation(description: "Store reload is waiting for its inventory")
        let releaseRead = DispatchSemaphore(value: 0)
        let fixture = try AccountEditorFixture(beforeInventoryRead: {
            guard holdRead.withLock({ $0 }) else { return }
            storeRead.fulfill()
            releaseRead.wait()
        })
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let waitingForLayout = expectation(description: "Initial page is waiting for layout")
        let finishedLayout = expectation(description: "Initial layout completes during store reload")
        let layout = TestGate<Void>()
        let controller = AccountEditorController(wallet: try XCTUnwrap(fixture.manager.wallets.first),
                                                 services: .testing(wallets: fixture.manager), access: NativeWalletAccess(fixture.accessFixture.access))
        var firstLayout = true
        controller.waitForPreviewLayout = {
            guard firstLayout else { await Task.yield(); return }
            firstLayout = false
            waitingForLayout.fulfill()
            await layout.wait()
            finishedLayout.fulfill()
        }
        defer {
            holdRead.withLock { $0 = false }
            releaseRead.signal()
            layout.resolve(())
            fixture.accessFixture.access.lock(reason: .background)
        }
        controller.loadViewIfNeeded()
        await fulfillment(of: [waitingForLayout], timeout: 5)
        let state = try XCTUnwrap(controller.previewState)
        let initialCount = state.accounts.count
        XCTAssertGreaterThan(initialCount, 0)
        controller.view.frame.size.height = 2_000
        controller.tableView.frame = controller.view.bounds
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        holdRead.withLock { $0 = true }
        let reload = Task { await fixture.manager.reloadFromStore() }
        await fulfillment(of: [storeRead], timeout: 5)
        XCTAssertEqual(fixture.manager.loadState, .ready)

        layout.resolve(())
        await fulfillment(of: [finishedLayout], timeout: 2)
        await Task.yield()
        holdRead.withLock { $0 = false }
        releaseRead.signal()
        let loaded = await reload.value
        XCTAssertTrue(loaded)

        await expectEventually(timeout: 5) { state.accounts.count > initialCount }
        XCTAssertFalse(state.canRetry)
    }

    func testCachedPreviewFailureKeepsRetryVisibleWhileScrolling() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let host = try AccountEditorHost(manager: fixture.manager, access: fixture.accessFixture.access)
        defer { host.close() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host.controller.inNavigationController
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let controller = host.controller
        let state = try XCTUnwrap(controller.previewState)
        await expectEventually(timeout: 5) { state.canEdit }
        controller.view.layoutIfNeeded()
        controller.tableView.layoutIfNeeded()
        XCTAssertGreaterThan(controller.tableView.contentSize.height, controller.tableView.bounds.height)
        let table = controller.tableView
        let original = table.convert(table.bounds, to: controller.view)
        let offset = table.contentOffset

        fixture.reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(fixture.manager, succeeds: false)
        await expectEventually {
            window.layoutIfNeeded()
            return state.canRetry && table.bounds.height < original.height
        }
        let adjusted = table.convert(table.bounds, to: controller.view)
        let retryRegion = CGRect(x: adjusted.minX, y: adjusted.maxY, width: adjusted.width,
                                 height: original.maxY - adjusted.maxY)
        XCTAssertEqual(state.loadPresentation, .failed)
        XCTAssertGreaterThanOrEqual(retryRegion.height, 92)
        XCTAssertTrue(controller.view.bounds.contains(retryRegion))
        XCTAssertEqual(table.contentOffset, offset)
        table.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(table.convert(table.bounds, to: controller.view), adjusted)
        let center = controller.view.convert(CGPoint(x: retryRegion.midX, y: retryRegion.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(center, with: nil))
        XCTAssertTrue(hit.isDescendant(of: controller.view))
        XCTAssertFalse(hit.isDescendant(of: table))
    }

    func testThresholdDemandCoalescesWithPendingInitialLayout() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let access = fixture.accessFixture
        try access.unlock()
        let waitingForLayout = expectation(description: "Initial paging activation waits for layout")
        let layout = TestGate<Void>()
        let controller = AccountEditorController(wallet: try XCTUnwrap(fixture.manager.wallets.first),
                                                 services: .testing(wallets: fixture.manager), access: NativeWalletAccess(access.access))
        var firstLayout = true
        controller.waitForPreviewLayout = {
            guard firstLayout else { await Task.yield(); return }
            firstLayout = false
            waitingForLayout.fulfill()
            await layout.wait()
        }
        controller.loadViewIfNeeded()
        defer {
            layout.resolve(())
            access.access.lock(reason: .background)
        }
        await fulfillment(of: [waitingForLayout], timeout: 5)
        let state = try XCTUnwrap(controller.previewState)
        let initialCount = state.accounts.count
        XCTAssertGreaterThan(initialCount, 0)
        controller.view.frame.size.height = 2_000
        controller.tableView.frame = controller.view.bounds
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()

        controller.tableView(controller.tableView, willDisplay: UITableViewCell(),
                             forRowAt: IndexPath(row: initialCount - 1, section: 0))
        layout.resolve(())

        await expectEventually(timeout: 5) { state.accounts.count > initialCount }
    }

    func testExternalWalletRemovalDoesNotRenewWalletAccess() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let access = fixture.accessFixture
        try access.unlock()
        let host = try AccountEditorHost(manager: fixture.manager, access: access.access)
        defer { host.close() }
        access.advance(by: .seconds(60))
        let expirationCount = access.scheduler.expirations.count

        fixture.reader.attributes = []
        fixture.reader.walletData = [:]
        await assertWalletReload(fixture.manager)

        XCTAssertEqual(host.departures, 1)
        XCTAssertEqual(access.scheduler.expirations.count, expirationCount)
    }

    func testWalletRemovedBeforeOrDuringPresentationDismissesEditorAfterAppearance() async throws {
        for removedBeforeLoading in [true, false] {
            let fixture = try AccountEditorFixture()
            addTeardownBlock { try await fixture.tearDown() }
            await assertWalletReload(fixture.manager)
            let controller = AccountEditorController(wallet: try XCTUnwrap(fixture.manager.wallets.first),
                                                 services: .testing(wallets: fixture.manager), access: NativeWalletAccess(fixture.accessFixture.access))
            func beginPresentation() {
                controller.loadViewIfNeeded()
                controller.beginAppearanceTransition(true, animated: true)
            }
            if !removedBeforeLoading { beginPresentation() }
            fixture.reader.attributes = []
            fixture.reader.walletData = [:]
            await assertWalletReload(fixture.manager)
            if removedBeforeLoading { beginPresentation() }

            XCTAssertEqual(controller.dismissals, 0)
            XCTAssertFalse(controller.previewState?.canSave == true)
            controller.endAppearanceTransition()

            XCTAssertEqual(controller.dismissals, 1)
            XCTAssertNil(controller.previewState)
        }
    }

    func testWalletDeletionDismissesEditorAndPresentedAlert() async throws {
        let fixture = try AccountEditorFixture()
        addTeardownBlock { try await fixture.tearDown() }
        await assertWalletReload(fixture.manager)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            presenter.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        let controller = EditAccountsViewController(wallet: try XCTUnwrap(fixture.manager.wallets.first),
                                                    services: .testing(wallets: fixture.manager), access: NativeWalletAccess(fixture.accessFixture.access))
        let navigation = controller.inNavigationController
        let editorPresented = expectation(description: "Editor presented")
        presenter.present(navigation, animated: false) { editorPresented.fulfill() }
        await fulfillment(of: [editorPresented], timeout: 3)
        XCTAssertTrue(presenter.presentedViewController === navigation)
        let alert = UIAlertController(title: "Save failed", message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        let alertPresented = expectation(description: "Error alert presented")
        controller.present(alert, animated: false) { alertPresented.fulfill() }
        await fulfillment(of: [alertPresented], timeout: 3)
        XCTAssertTrue(controller.presentedViewController === alert)

        fixture.reader.attributes = []
        fixture.reader.walletData = [:]
        await assertWalletReload(fixture.manager)

        await expectEventually(timeout: 3) { presenter.presentedViewController == nil }
        XCTAssertNil(navigation.presentingViewController)
        XCTAssertNil(alert.presentingViewController)
    }
#endif
}

private final class SmallPageAccountEditorPreview: AccountPreviewSession {
    private struct State {
        var invalidated = false
        var requestedPages = [Int]()
    }

    private let accounts: [WalletAccount]
    private let state = Mutex(State())

    var requestedPages: [Int] { state.withLock { $0.requestedPages } }
    var status: WalletPreviewSession.Status { state.withLock { $0.invalidated ? .invalidated : .active } }

    init(accounts: [WalletAccount]) { self.accounts = accounts }

    func previewAccounts(page: Int) async throws -> [WalletAccount] {
        try state.withLock { state in
            guard !state.invalidated else { throw CancellationError() }
            state.requestedPages.append(page)
        }
        return accounts.indices.contains(page) ? [accounts[page]] : []
    }

    func invalidate() { state.withLock { $0.invalidated = true } }
}

private final class HeldAccountEditorPreviewCreation: Sendable {
    let entered = XCTestExpectation(description: "Preview session creation is pending")
    private let cancellationCount = Mutex(0)
    let returned = XCTestExpectation(description: "Pending preview session creation returns")
    private let heldCall: Int
    private let callCount = Mutex(0)
    private let result = TestGate<Void>()

    var calls: Int { callCount.withLock { $0 } }
    var cancellations: Int { cancellationCount.withLock { $0 } }

    init(heldCall: Int) { self.heldCall = heldCall }

    func makeSession(manager: WalletsManager, wallet: WalletSnapshot,
                     access: WalletAccessSession) async throws -> any AccountPreviewSession {
        let call = callCount.withLock { $0 += 1; return $0 }
        if call == heldCall {
            await withTaskCancellationHandler {
                entered.fulfill()
                await result.wait()
            } onCancel: {
                self.cancellationCount.withLock { $0 += 1 }
            }
            returned.fulfill()
            try Task.checkCancellation()
        }
        return try await manager.previewSession(wallet: wallet, access: access)
    }

    func release() { result.resolve(()) }
}

@MainActor
private final class AccountEditorFixture {
    private static let walletID = "account-editor"
    let reader: KeychainCopyMatchingStub
    let manager: WalletsManager
    let accessFixture: WalletAccessTestFixture
    private let sourceMutator: AccountEditorSourceMutator
#if os(iOS) || os(visionOS)
    private let vaultHost: SafariApprovalVaultHost
    private let vaultKeys: AccountEditorApprovalKeys
    private let vaultURL: URL
    private let directory: URL
    private let defaultsSuite: String
#endif

    init(beforeInventoryRead: @escaping @Sendable () -> Void = {}, beforeUpdate: @escaping @Sendable () -> OSStatus = { errSecSuccess }, postMutation: @escaping @MainActor @Sendable () -> Void = {
        NotificationCenter.default.post(name: .walletsChanged, object: nil, userInfo: nil)
    }) throws {
        let accessFixture = WalletAccessTestFixture(password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, as: UTF8.self))
        self.accessFixture = accessFixture
        try accessFixture.unlock()
        let reader = KeychainCopyMatchingStub()
        let sourceMutator = AccountEditorSourceMutator()
        self.reader = reader
        self.sourceMutator = sourceMutator
        reader.attributes = [reader.walletAttributes(id: Self.walletID)]
        reader.walletData = [Self.walletID: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
#if os(iOS) || os(visionOS)
        let defaultsSuite = "AccountEditorTests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(defaultsSuite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultURL = directory.appendingPathComponent("approval-vault")
        let keys = AccountEditorApprovalKeys()
        let vaultHost = SafariApprovalVaultHost(
            vault: SafariApprovalVault(fileURL: vaultURL, keyStore: keys),
            defaults: UserDefaultsPreferenceStorage(suiteName: defaultsSuite)!, integrityKeyStore: keys, sourceSnapshot: { nil }
        )
        self.defaultsSuite = defaultsSuite
        self.directory = directory
        self.vaultURL = vaultURL
        self.vaultKeys = keys
        self.vaultHost = vaultHost
#endif
        let keychain = Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true { beforeInventoryRead() }
            return reader.copyMatching(query, result)
        }, add: { _, _ in
            XCTFail("Account editing must not add Keychain items")
            return errSecParam
        }, update: { query, attributes in
            let status = beforeUpdate()
            guard status == errSecSuccess else { return status }
            guard let key = (query as NSDictionary)[kSecAttrAccount as String] as? String,
                  key.hasPrefix("org.lil.wallet.wallet."),
                  let data = (attributes as NSDictionary)[kSecValueData as String] as? Data else { return errSecParam }
            reader.walletData[String(key.dropFirst("org.lil.wallet.wallet.".count))] = data
            return errSecSuccess
        }, delete: { _ in
            XCTFail("Account editing must not delete Keychain items")
            return errSecParam
        })
        manager = WalletsManager(
            keychain: keychain,
            walletSourceMutator: sourceMutator,
            notifications: WalletStoreChangeNotifications(
                postLocalChange: { NotificationCenter.default.post(name: .walletsChanged, object: nil) },
                postMutation: postMutation,
                startObserving: { _, _ in }, stopObserving: { _ in }, isExternalChange: { _ in false }
            ),
            authorityID: accessFixture.authorityID
        )
#if os(iOS) || os(visionOS)
        manager.approvalVaultHost = vaultHost
#endif
    }

    func verifySourceMutation() throws {
        XCTAssertEqual(sourceMutator.calls, 1)
#if os(iOS) || os(visionOS)
        XCTAssertEqual(vaultKeys.removalCount, 1)
        XCTAssertEqual(try Data(contentsOf: vaultURL), Data())
#endif
    }

    func tearDown() async throws {
#if os(iOS) || os(visionOS)
        await vaultHost.waitForReconciliation()
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        try FileManager.default.removeItem(at: directory)
#endif
    }

    func replaceAccounts(_ accounts: [WalletAccount]) async throws {
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON))
        let existing = WalletSnapshot(WalletContainer(id: Self.walletID, key: key))
        for account in existing.accounts {
            key.removeAccountForCoinDerivationPath(coin: account.coin, derivationPath: account.derivationPath)
        }
        for account in accounts {
            key.addAccountDerivation(address: account.address, coin: account.coin,
                derivation: account.derivation, derivationPath: account.derivationPath,
                publicKey: account.publicKey, extendedPublicKey: account.extendedPublicKey)
        }
        reader.attributes = [reader.walletAttributes(id: Self.walletID)]
        reader.walletData = [Self.walletID: try XCTUnwrap(key.exportJSON())]
        await assertWalletReload(manager)
    }
}

private final class AccountEditorSourceMutator: WalletSourceMutating {
    private let mutations = Mutex(0)
    var calls: Int { mutations.withLock { $0 } }

    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        let prepared = try preparing()
        try beforeCommit()
        mutations.withLock { $0 += 1 }
        return try commit(prepared.payload)
    }
}

#if os(iOS) || os(visionOS)
private final class AccountEditorApprovalKeys: SafariApprovalKeyStoring, SafariApprovalIntegrityKeyStoring {
    private struct State {
        var keys = [SafariApprovalKeyIdentity: Data]()
        var removals = 0
    }
    private let state = Mutex(State())

    var removalCount: Int { state.withLock { $0.removals } }

    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws {
        let data = try key.withUnsafeBytes { Data($0) }
        state.withLock { $0.keys[identity] = data }
    }

    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes {
        try state.withLock {
            guard let key = $0.keys[identity] else { throw SafariApprovalVault.Error.invalidKey }
            return SecretBytes(copying: key)
        }
    }

    func availability(identities: [SafariApprovalKeyIdentity]) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] {
        state.withLock { state in
            Dictionary(uniqueKeysWithValues: identities.map { ($0, state.keys[$0] == nil ? .missing : .present) })
        }
    }

    func removeAll() throws {
        state.withLock {
            $0.keys.removeAll()
            $0.removals += 1
        }
    }

    func loadOrCreate() throws -> SecretBytes {
        SecretBytes(copying: Data(repeating: 0x47, count: 32))
    }
}
#endif

@MainActor
private final class AccountEditorHost {
#if os(macOS)
    let controller: EditAccountsViewController
    private let window: AccountEditorWindow
    let windowController: WalletWindowController
    var departures: Int { window.departures }
#else
    let controller: AccountEditorController
    var departures: Int { controller.dismissals }
#endif

    init(manager: WalletsManager, access: WalletAccessController, wallet: WalletSnapshot? = nil,
         configure: (EditAccountsViewController) -> Void = { _ in }) throws {
        let initial = try XCTUnwrap(wallet ?? manager.wallets.first)
#if os(macOS)
        let services = WalletListServices.testing(wallets: manager)
        controller = EditAccountsViewController(wallet: initial, services: services, access: NativeWalletAccess(access)) {
            AccountsListViewController(access: $0, services: services)
        }
        window = AccountEditorWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windowController = WalletWindowController(window: window)
        windowController.bindAccess(access, unlock: {})
#else
        controller = AccountEditorController(wallet: initial, services: .testing(wallets: manager), access: NativeWalletAccess(access))
#endif
        configure(controller)
        _ = controller.view
#if os(macOS)
        windowController.installProtectedContent(controller, access: controller.walletAccess)
        XCTAssertTrue(windowController.contentViewController === controller)
#else
        controller.view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        controller.view.layoutIfNeeded()
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
#endif
    }

#if os(macOS)
    func showWindow() { window.orderFront(nil) }
    func closeWindow() { window.close() }
#endif

    func close() {
#if os(macOS)
        if window.contentViewController === controller { controller.cancelEditing() }
        window.contentViewController = nil
        window.close()
#else
        if departures == 0 { controller.cancelEditing() }
#endif
    }
}

#if os(macOS)
@MainActor
private final class AccountEditorWindow: NSPanel {
    private(set) var departures = 0

    override var contentViewController: NSViewController? {
        didSet {
            if oldValue is EditAccountsViewController, contentViewController !== oldValue { departures += 1 }
        }
    }
}
#else
@MainActor
private final class AccountEditorController: EditAccountsViewController {
    private(set) var dismissals = 0

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        dismissals += 1
        completion?()
    }
}
#endif

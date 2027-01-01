import WalletDomain
@testable import WalletAuthority
import AppKit
import Security
import Synchronization
import XCTest
@testable import Big_Wallet

@MainActor
final class AccountsListViewControllerTests: XCTestCase {
    func testCustomNetworkRecoveryRequiresConfirmationAndUsesCapturedAccess() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let session = try host.controller.walletAccess.requireCurrentAccess()
        let recovery = CustomNetworkRecovery(archive: Data([1, 2, 3]))
        var preparations = 0
        var resets = 0
        host.actions.prepareRecovery = { access in
            XCTAssertTrue(access === session)
            preparations += 1
            return recovery
        }
        host.actions.recover = { token, access in
            XCTAssertEqual(token.archive, recovery.archive)
            XCTAssertTrue(access === session)
            resets += 1
        }

        host.controller.repairCustomNetworks()
        host.controller.repairCustomNetworks()
        await expectEventually { host.sheetContains(Strings.resetCustomNetworks) }
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(resets, 0)
        XCTAssertTrue(host.sheetContains(Strings.customNetworkRecoveryExplanation))
        let confirmation = try XCTUnwrap(host.window.attachedSheet)
        host.window.endSheet(confirmation, returnCode: .alertSecondButtonReturn)

        await expectEventually { host.sheetContains(Strings.customNetworksReset) }
        XCTAssertEqual(resets, 1)
    }

    func testHealthyCustomNetworksDoNotOfferAReset() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        host.actions.prepareRecovery = { _ in nil }
        host.actions.recover = { _, _ in XCTFail("Healthy networks were reset") }

        host.controller.repairCustomNetworks()

        await expectEventually { host.sheetContains(Strings.customNetworksReady) }
        XCTAssertTrue(host.sheetContains(Strings.customNetworksNoRepairNeeded))
    }

    func testCustomNetworkRecoveryCancelsPendingWalletAuthentication() async throws {
        for operation in WalletOperationRecoveryHost.Operation.allCases {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let inspection = TestGate<Void>()
            defer { inspection.resolve(()) }
            let inspected = expectation(description: "Network inspection started")
            host.actions.prepareRecovery = { _ in
                inspected.fulfill()
                await inspection.wait()
                return nil
            }
            host.actions.recover = { _, _ in XCTFail("Healthy networks were reset") }
            try await host.begin(operation)

            host.controller.repairCustomNetworks()

            await fulfillment(of: [inspected, host.authentication.cancelled], timeout: 3)
            host.authentication.complete()
            await fulfillment(of: [host.authentication.returned], timeout: 3)
            XCTAssertFalse(host.didPerform(.export))
            XCTAssertFalse(host.didPerform(.delete))
            XCTAssertNil(host.window.attachedSheet)
            inspection.resolve(())
            await expectEventually { host.sheetContains(Strings.customNetworksReady) }
            XCTAssertFalse(host.didPerform(.export))
            XCTAssertFalse(host.didPerform(.delete))
        }
    }

    func testNetworkRepairRemainsAvailableDuringRenameButWaitsForRemovals() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let controller = host.controller
        let edits = try XCTUnwrap((host.window.windowController as? WalletWindowController)?.walletEdits)
        let item = NSMenuItem(title: Strings.repairCustomNetworks, action: #selector(controller.repairCustomNetworks), keyEquivalent: "")
        let pending = TestGate<Void>()
        defer { pending.resolve(()) }
        edits.start(.removal(.account), in: host.window, access: controller.walletAccess) { _ in await pending.wait() }
        XCTAssertFalse(controller.validateMenuItem(item))
        pending.resolve(())
        await expectEventually { edits.isEmpty }
        XCTAssertTrue(controller.validateMenuItem(item))

        let rename = TestGate<Void>()
        defer { rename.resolve(()) }
        controller.saveName(for: try XCTUnwrap(host.manager.wallets.first)) { _ in await rename.wait() }
        XCTAssertTrue(edits.isSavingName)
        XCTAssertTrue(controller.validateMenuItem(item))
        host.actions.prepareRecovery = { _ in nil }
        controller.repairCustomNetworks()
        await expectEventually { host.sheetContains(Strings.customNetworksReady) }
        XCTAssertTrue(edits.isSavingName)
        rename.resolve(())
        await expectEventually { edits.isEmpty }
    }

    func testNetworkRepairRestoresWalletMenuWhenRenameFinishesDuringConfirmation() async throws {
        for reset in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let controller = host.controller
            let edits = try XCTUnwrap((host.window.windowController as? WalletWindowController)?.walletEdits)
            let header = try XCTUnwrap(controller.tableView.rowView(atRow: 0, makeIfNecessary: true) as? AccountsHeaderRowView)
            let menu = PopupRecordingMenu()
            menu.delegate = header
            header.titleButton.menu = menu
            var enabled = [Bool]()
            menu.onPopup = { [weak menu] in
                enabled = menu?.items.filter { !$0.isSeparatorItem }.map(\.isEnabled) ?? []
            }

            let rename = TestGate<Void>()
            defer { rename.resolve(()) }
            controller.saveName(for: try XCTUnwrap(host.manager.wallets.first)) { _ in await rename.wait() }
            XCTAssertTrue(edits.isSavingName)
            host.actions.prepareRecovery = { _ in CustomNetworkRecovery(archive: Data()) }
            host.actions.recover = { _, _ in XCTAssertTrue(reset) }
            controller.repairCustomNetworks()
            await expectEventually { host.sheetContains(Strings.resetCustomNetworks) }
            rename.resolve(())
            await expectEventually { edits.isEmpty }
            header.showMenu()
            XCTAssertEqual(enabled, [false, false, false, false])

            let confirmation = try XCTUnwrap(host.window.attachedSheet)
            host.window.endSheet(confirmation, returnCode: reset ? .alertSecondButtonReturn : .alertFirstButtonReturn)
            if reset {
                await expectEventually { host.sheetContains(Strings.customNetworksReset) }
                host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            }
            await expectEventually { host.window.attachedSheet == nil && controller.tableView.isEnabled }
            XCTAssertTrue(controller.tableView.rowView(atRow: 0, makeIfNecessary: false) === header)
            header.showMenu()
            XCTAssertEqual(enabled, [true, true, true, true])
        }
    }

    func testDeferredRenameFailureWaitsForNetworkRepairToFinish() async throws {
        for needsReset in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let rename = TestGate<Void>()
            defer { rename.resolve(()) }
            let failed = expectation(description: "Rename failed during export")
            host.controller.saveName(for: try XCTUnwrap(host.manager.wallets.first)) { _ in
                await rename.wait()
                failed.fulfill()
                throw CocoaError(.fileWriteUnknown)
            }
            try await host.begin(.export)
            rename.resolve(())
            await fulfillment(of: [failed], timeout: 3)

            let inspection = TestGate<Void>()
            defer { inspection.resolve(()) }
            host.actions.prepareRecovery = { _ in
                await inspection.wait()
                return needsReset ? CustomNetworkRecovery(archive: Data()) : nil
            }
            host.actions.recover = { _, _ in XCTFail("Unexpected reset") }
            host.controller.repairCustomNetworks()
            await fulfillment(of: [host.authentication.cancelled], timeout: 3)
            host.authentication.complete()
            await fulfillment(of: [host.authentication.returned], timeout: 3)
            XCTAssertNil(host.window.attachedSheet)
            inspection.resolve(())

            await expectEventually { host.sheetContains(needsReset ? Strings.resetCustomNetworks : Strings.customNetworksReady) }
            host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            await expectEventually { host.sheetContains(Strings.failedToSaveName) }
        }
    }

    func testPendingCustomNetworkRecoveryIsCancelledOnLockOrRetirement() async throws {
        for lock in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let controller = host.controller
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let entered = expectation(description: "Recovery inspection started")
            let returned = expectation(description: "Recovery inspection returned")
            host.actions.prepareRecovery = { _ in
                entered.fulfill()
                await gate.wait()
                XCTAssertTrue(Task.isCancelled)
                returned.fulfill()
                return CustomNetworkRecovery(archive: Data())
            }
            host.actions.recover = { _, _ in XCTFail("A retired repair reset networks") }
            controller.repairCustomNetworks()
            await fulfillment(of: [entered], timeout: 3)
            if lock {
                host.access.access.lock(reason: .background)
                try host.access.unlock()
            } else {
                controller.retire()
            }
            gate.resolve(())
            await fulfillment(of: [returned], timeout: 3)
            await Task.yield()
            XCTAssertNil(host.window.attachedSheet)
        }
    }

    func testCustomNetworkResetConfirmationCannotOutliveWalletAccess() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        host.actions.prepareRecovery = { _ in CustomNetworkRecovery(archive: Data()) }
        host.actions.recover = { _, _ in XCTFail("Stale confirmation reset networks") }
        host.controller.repairCustomNetworks()
        await expectEventually { host.sheetContains(Strings.resetCustomNetworks) }

        host.access.access.lock(reason: .background)
        try host.access.unlock()

        await expectEventually { host.window.attachedSheet == nil }
    }

    func testCustomNetworkRepairReportsTemporaryCredentialFailureBeforeInspection() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        host.access.keychain.readStatus = errSecInteractionNotAllowed
        host.actions.prepareRecovery = { _ in
            XCTFail("Inspected networks without a verified credential")
            return nil
        }

        host.controller.repairCustomNetworks()

        await expectEventually { host.sheetContains(Strings.customNetworkRecoveryFailed) }
        XCTAssertTrue(host.sheetContains(Strings.customNetworkRecoveryRetry))
        XCTAssertTrue(host.controller.walletAccess.validateCurrentAccess())
    }

    func testCustomNetworkRecoveryFailureOffersAFreshRetry() async throws {
        for failure in [CustomNetworkRecoveryError.changed, .unavailable] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            var preparations = 0
            host.actions.prepareRecovery = { _ in
                preparations += 1
                return CustomNetworkRecovery(archive: Data())
            }
            host.actions.recover = { _, _ in throw failure }
            host.controller.repairCustomNetworks()
            await expectEventually { host.sheetContains(Strings.resetCustomNetworks) }
            host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertSecondButtonReturn)
            await expectEventually { host.sheetContains(Strings.customNetworkRecoveryFailed) }
            let message = switch failure {
            case .changed: Strings.customNetworkRecoveryChanged
            case .unavailable: Strings.customNetworkRecoveryRetry
            }
            XCTAssertTrue(host.sheetContains(message))
            host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            await expectEventually { host.window.attachedSheet == nil }
            host.actions.prepareRecovery = { _ in preparations += 1; return nil }

            host.controller.repairCustomNetworks()

            await expectEventually { host.sheetContains(Strings.customNetworksReady) }
            XCTAssertEqual(preparations, 2)
        }
    }

    private func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.editableField(in: $0) }.first
    }

    func testReturningFromImportPreservesWalletServicesAccessAndHandlers() async throws {
        try await assertAccountsReturn { original, window in
            _ = original.perform(NSSelectorFromString("didClickImportAccount"))
            let importer = try XCTUnwrap(window.contentViewController as? ImportViewController)
            importer.cancel()
        }
    }

    func testReturningFromAccountEditorPreservesWalletServicesAccessAndHandlers() async throws {
        try await assertAccountsReturn { original, window in
            let header = try XCTUnwrap(original.tableView.rowView(atRow: 0, makeIfNecessary: true))
            original.didClickEditAccounts(sender: header)
            let editor = try XCTUnwrap(window.contentViewController as? EditAccountsViewController)
            editor.cancelEditing()
        }
    }

    private func assertAccountsReturn(_ navigate: (AccountsListViewController, NSWindow) throws -> Void) async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let access = NativeWalletAccess(try unlockedWalletAccessForTesting())
        let session = try access.requireCurrentAccess()
        var saved = [String]()
        let names = AccountNames(wallet: { _ in "Test wallet" }, account: { _, _ in "Test account" })
        let services = WalletListServices.testing(wallets: manager, names: names, rename: { target, selected, name, current in
            XCTAssertTrue(target.hasSameAccountSource(as: wallet))
            XCTAssertEqual(selected, account)
            XCTAssertTrue(current === session)
            saved.append(name)
        })
        var openedURLs = [URL]()
        var authentications = [AuthenticationReason]()
        let original = AccountsListViewController(access: access, services: services, openExplorer: { openedURLs.append($0) },
            authenticate: { _, reason, _ in
                authentications.append(reason)
                return nil
            })
        let window = accountSelectionWindow(controller: original)
        defer { window.close() }
        try navigate(original, window)
        let returned = try XCTUnwrap(window.contentViewController as? AccountsListViewController)
        XCTAssertFalse(original === returned)
        XCTAssertEqual(returned.walletAccess.generation, access.generation)
        let header = try XCTUnwrap(returned.tableView.rowView(atRow: 0, makeIfNecessary: true) as? AccountsHeaderRowView)
        XCTAssertEqual(header.titleButton.title, "Test wallet")
        let owner = try XCTUnwrap(window.windowController as? WalletWindowController)
        owner.approvalPeer = PeerMeta(title: "wallet.example")
        let explore = NSSelectorFromString("didClickViewOnExplorer:")
        let explorerItem = try XCTUnwrap(returned.menuForRow(1)?.items.first { $0.action == explore })
        _ = returned.perform(explore, with: explorerItem)
        XCTAssertEqual(openedURLs, [try XCTUnwrap(account.coin.explorersFor(address: account.address).first?.1)])

        returned.didClickRemoveWallet(sender: header)
        let warning = try XCTUnwrap(window.attachedSheet)
        window.endSheet(warning, returnCode: .alertFirstButtonReturn)
        await expectEventually { authentications == [.removeWallet] }

        let rename = NSSelectorFromString("didClickEditAccountName:")
        let item = try XCTUnwrap(returned.menuForRow(1)?.items.first { $0.action == rename })
        _ = returned.perform(rename, with: item)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let field = try XCTUnwrap(sheet.contentView.flatMap { editableField(in: $0) })
        XCTAssertEqual(field.stringValue, "Test account")
        field.stringValue = "Savings"
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await expectEventually { saved == ["Savings"] }
    }

    func testNameEditorOnlySavesChangedText() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        let cases: [(String?, String, [String])] = [
            (nil, "", []), ("Savings", "Savings", []), (nil, "Savings", ["Savings"]), ("Savings", "", [""])
        ]
        for (initial, draft, expected) in cases {
            var saved = [String]()
            host.controller.presentNameEditor(for: try XCTUnwrap(host.manager.wallets.first), initialName: initial, placeholder: Strings.multicoinWallet) { saved.append($0) }
            let sheet = try XCTUnwrap(host.window.attachedSheet)
            let field = try XCTUnwrap(sheet.contentView.flatMap { editableField(in: $0) })
            XCTAssertEqual(field.stringValue, initial ?? "")
            field.stringValue = draft
            let previous = host.access.scheduler.expirations.count
            host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            await expectEventually { host.access.scheduler.expirations.count > previous && host.window.attachedSheet == nil }
            XCTAssertEqual(saved, expected)
        }
    }

    func testOpenNameEditorReportsStoreFailureAtConfirmation() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        host.controller.presentNameEditor(for: try XCTUnwrap(host.manager.wallets.first), initialName: "Savings", placeholder: Strings.multicoinWallet) { _ in
            XCTFail("Saved a name while the wallet store was unavailable")
        }
        let sheet = try XCTUnwrap(host.window.attachedSheet)
        let field = try XCTUnwrap(sheet.contentView.flatMap { editableField(in: $0) })
        field.stringValue = "Daily"
        host.reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(host.manager, succeeds: false)
        host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await expectEventually { host.sheetContains(Strings.failedToSaveName) }
    }

    func testOpenNameEditorRechecksOnlyTheSelectedLabelTarget() async throws {
        for renamingAccount in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
            windowController.approvalPeer = PeerMeta(title: "wallet.example")
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            var saved = false
            host.controller.presentNameEditor(for: wallet, account: renamingAccount ? account : nil,
                initialName: nil, placeholder: Strings.multicoinWallet) { _ in saved = true }
            let sheet = try XCTUnwrap(host.window.attachedSheet)
            let field = try XCTUnwrap(sheet.contentView.flatMap { editableField(in: $0) })
            field.stringValue = "Savings"
            let data = try XCTUnwrap(host.reader.walletData[wallet.id])
            var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            changed["address"] = String(repeating: "0", count: 40)
            host.reader.walletData[wallet.id] = try JSONSerialization.data(withJSONObject: changed)
            await assertWalletReload(host.manager)

            host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            await expectEventually { saved || host.sheetContains(Strings.failedToSaveName) }
            XCTAssertEqual(saved, !renamingAccount)
            XCTAssertEqual(host.sheetContains(Strings.failedToSaveName), renamingAccount)
        }
    }

    func testHealthyRefreshPreservesAnAlreadyRevealedSecret() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let sheet = try XCTUnwrap(host.window.attachedSheet)
        host.inventory.holdNextRead()
        let refresh = Task { await host.manager.reloadFromStore() }
        defer { refresh.cancel(); host.inventory.release() }
        await fulfillment(of: [host.inventory.entered], timeout: 3)
        XCTAssertTrue(host.didPerform(.export))
        XCTAssertTrue(host.window.attachedSheet === sheet)
        host.inventory.release()
        let loaded = await refresh.value
        XCTAssertTrue(loaded)
        await expectEventually { host.didPerform(.export) }
        XCTAssertTrue(host.window.attachedSheet === sheet)
    }

    func testExternalStoreChangeMasksTheSecretBeforeTheInventoryReadFinishes() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        host.reader.walletData[id] = try XCTUnwrap(host.reader.walletData[id]) + Data([32])
        host.inventory.holdNextRead()
        let refresh = host.manager.handleExternalWalletStoreChange()
        defer { refresh.cancel(); host.inventory.release() }
        XCTAssertFalse(host.didPerform(.export))
        await fulfillment(of: [host.inventory.entered], timeout: 3)
        XCTAssertFalse(host.didPerform(.export))
        host.inventory.release()
        await refresh.value
        await expectEventually { host.window.attachedSheet == nil }
    }

    func testLastAccountRemovalHasOneCompleteWarningAndFreshAuthentication() async throws {
        for confirms in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            var authentications = 0
            host.actions.authenticate = { _, _, _ in authentications += 1; return nil }
            let remove = NSSelectorFromString("didClickRemoveAccount:")
            let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == remove })
            let warnings = Mutex([String]())
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak window = host.window] _ in
                MainActor.assumeIsolated {
                    guard let modal = NSApp.modalWindow else { return }
                    @MainActor func text(_ view: NSView) -> String {
                        ((view as? NSTextField)?.stringValue ?? "") + "\n" + view.subviews.map { text($0) }.joined(separator: "\n")
                    }
                    let warning = modal.contentView.map { text($0) } ?? ""
                    warnings.withLock { $0.append(warning) }
                    XCTAssertEqual(modal.defaultButtonCell?.title, Strings.cancel)
                    NSApp.stopModal(withCode: confirms ? .alertSecondButtonReturn : .alertFirstButtonReturn)
                    modal.orderOut(nil)
                    window?.makeKeyAndOrderFront(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            _ = host.controller.perform(remove, with: item)
            timer.invalidate()
            if confirms { await expectEventually { authentications == 1 } }
            let displayed = warnings.withLock { $0 }
            XCTAssertEqual(displayed.count, 1)
            XCTAssertTrue(displayed.first?.contains(Strings.removingTheLastAccount) == true)
            XCTAssertTrue(displayed.first?.contains(Strings.removedWalletsCantBeRecovered) == true)
            XCTAssertEqual(authentications, confirms ? 1 : 0)
            XCTAssertFalse(host.didPerform(.delete))
        }
    }

    func testFailedRefreshDismissesRemovalWarningAndAllowsFreshConfirmation() async throws {
        for asSheet in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let owner = try XCTUnwrap(host.window.windowController as? WalletWindowController)
            let peer = PeerMeta(title: "wallet.example")
            host.actions.authenticate = { _, _, _ in
                XCTFail("Dismissing the warning must not authenticate a deletion")
                return nil
            }
            let header = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true))
            let showWarning: @MainActor () -> Void = { host.controller.didClickRemoveWallet(sender: header) }
            host.reader.attributesStatus = errSecInteractionNotAllowed
            if asSheet {
                owner.approvalPeer = peer
                showWarning()
                await expectEventually { host.sheetContains(Strings.removedWalletsCantBeRecovered) }
                await assertWalletReload(host.manager, succeeds: false)
                await expectEventually { host.window.attachedSheet == nil }
            } else {
                let dismissed = expectation(description: "Failed refresh closed the removal modal")
                let reloaded = expectation(description: "Wallet refresh returned")
                let reload = Timer(timeInterval: 0.05, repeats: false) { _ in
                    Task { @MainActor in
                        XCTAssertNotNil(NSApp.modalWindow)
                        await assertWalletReload(host.manager, succeeds: false)
                        reloaded.fulfill()
                    }
                }
                let timeout = Timer(timeInterval: 3, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        XCTFail("Removal warning survived the failed refresh")
                        let warning = NSApp.modalWindow
                        NSApp.abortModal()
                        warning?.orderOut(nil)
                    }
                }
                RunLoop.main.add(reload, forMode: .modalPanel)
                RunLoop.main.add(timeout, forMode: .modalPanel)
                defer { reload.invalidate(); timeout.invalidate() }
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        showWarning()
                        dismissed.fulfill()
                    }
                }
                await fulfillment(of: [dismissed, reloaded], timeout: 5)
                XCTAssertNil(NSApp.modalWindow)
            }
            XCTAssertFalse(host.manager.isStoreReady)
            XCTAssertFalse(host.didPerform(.delete))
            host.reader.attributesStatus = errSecSuccess
            await assertWalletReload(host.manager)
            owner.approvalPeer = peer
            let current = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true))
            host.controller.didClickRemoveWallet(sender: current)
            await expectEventually { host.sheetContains(Strings.removedWalletsCantBeRecovered) }
            host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertSecondButtonReturn)
            await expectEventually { host.window.attachedSheet == nil }
            XCTAssertFalse(host.didPerform(.delete))
        }
    }

    func testReplacingWalletBytesClearsAnAlreadyRevealedSecret() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        host.reader.walletData[id] = try XCTUnwrap(host.reader.walletData[id]) + Data([32])

        await assertWalletReload(host.manager)

        await expectEventually { host.window.attachedSheet == nil }
        XCTAssertFalse(host.didPerform(.export))
        XCTAssertNil(host.window.attachedSheet)
    }

    func testReusingHeaderRejectsItsOldMenuActions() throws {
        let header = AccountsHeaderRowView()
        let recorder = HeaderActionRecorder()
        let menu = PopupRecordingMenu()
        header.titleButton.menu = menu
        menu.delegate = header
        var items = [NSMenuItem]()
        menu.onPopup = { [weak menu] in items = menu?.items.filter { !$0.isSeparatorItem } ?? [] }
        header.setup(wallet: WalletSnapshot(id: "First", isMnemonic: true, accounts: []), delegate: recorder,
                     canEditAccounts: true, canExport: true, canRename: true)
        XCTAssertEqual(header.titleButton.accessibilityLabel(), header.titleButton.title)
        header.showMenu()
        XCTAssertEqual(items.count, 4)
        header.prepareForReuse()
        header.setup(wallet: WalletSnapshot(id: "Second", isMnemonic: true, accounts: []), delegate: recorder,
                     canEditAccounts: true, canExport: true, canRename: true)
        for item in items {
            _ = NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        }
        XCTAssertEqual(recorder.actions, [])
        header.showMenu()
        for item in items {
            _ = NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        }
        XCTAssertEqual(recorder.actions, ["edit", "rename", "export", "remove"])
    }

    func testRetainedMenuCannotRebindToReplacementWithTheSameIDAndAddress() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let previous = try XCTUnwrap(host.manager.wallets.first)
        let copy = NSSelectorFromString("didClickCopyAddress:")
        let explore = NSSelectorFromString("didClickViewOnExplorer:")
        let menu = try XCTUnwrap(host.controller.menuForRow(1))
        let copyItem = try XCTUnwrap(menu.items.first { $0.action == copy })
        let explorerItem = try XCTUnwrap(menu.items.first { $0.action == explore })
        let records = try accountlessRecoveryWalletRecords()
        let replacement = try XCTUnwrap(WalletStoredKey.importJSON(json: records.replacement))
        replacement.replaceAccounts(previous.accounts)
        host.reader.walletData[previous.id] = try XCTUnwrap(replacement.exportJSON())
        await assertWalletReload(host.manager)
        let current = try XCTUnwrap(host.manager.currentWallet(id: previous.id))
        XCTAssertFalse(current.hasSameAccountSource(as: previous))
        XCTAssertEqual(current.accounts, previous.accounts)
        XCTAssertNotEqual(WalletAccountListRow.makeRows(sections: WalletAccountSection.sections(for: [current])), WalletAccountListRow.makeRows(sections: WalletAccountSection.sections(for: [previous])))
        var openedURLs = [URL]()
        host.actions.openExplorer = { openedURLs.append($0) }
        let pasteboardChanges = NSPasteboard.general.changeCount
        _ = host.controller.perform(copy, with: copyItem)
        _ = host.controller.perform(explore, with: explorerItem)
        XCTAssertEqual(NSPasteboard.general.changeCount, pasteboardChanges)
        XCTAssertTrue(openedURLs.isEmpty)

        let fresh = try XCTUnwrap(host.controller.menuForRow(1))
        let freshExplorer = try XCTUnwrap(fresh.items.first { $0.action == explore })
        XCTAssertTrue(freshExplorer.target === host.controller)
        XCTAssertTrue(NSApp.sendAction(explore, to: freshExplorer.target, from: freshExplorer))
        XCTAssertEqual(openedURLs.count, 1)
    }

    func testRetainedMenuActionCannotCopyAnAccountFromAReusedRow() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let copy = NSSelectorFromString("didClickCopyAddress:")
        let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == copy })
        let id = "replacement-wallet"
        host.reader.attributes = [host.reader.walletAttributes(id: id)]
        host.reader.walletData = [id: WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture]
        await assertWalletReload(host.manager)
        host.controller.tableView.selectRowIndexes([1], byExtendingSelection: false)
        host.controller.menuDidClose(try XCTUnwrap(host.controller.tableView.menu))
        let previous = NSPasteboard.general.changeCount

        _ = host.controller.perform(copy, with: item)

        XCTAssertEqual(NSPasteboard.general.changeCount, previous)
    }

    func testConfirmedWalletDeletionReportsAKeychainFailure() async throws {
        let host = try await WalletOperationRecoveryHost(deleteStatus: errSecInteractionNotAllowed)
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        try await host.begin(.delete)
        let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        host.authentication.complete()

        await expectEventually { host.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(host.window.attachedSheet?.contentView)
        func containsFailure(_ view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == Strings.failedToRemoveWallet || view.subviews.contains(where: containsFailure)
        }
        XCTAssertTrue(containsFailure(sheet))
        XCTAssertNotNil(host.reader.walletData[wallet.id])
    }

    func testSuspendedAuthenticationDoesNotRetainTheAccountsController() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let entered = expectation(description: "authentication entered")
        let cancelled = expectation(description: "authentication cancelled on controller release")
        let returned = expectation(description: "authentication returned after controller release")
        let gate = TestGate<Void>()
        defer { gate.resolve(()) }
        host.actions.authenticate = { _, _, challenge in
            let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current }))
            return await withTaskCancellationHandler {
                entered.fulfill()
                await gate.wait()
                returned.fulfill()
                return grant
            } onCancel: {
                cancelled.fulfill()
            }
        }
        try await host.begin(.export, waitingFor: entered)
        weak let controller = host.controller

        host.releaseController()

        await fulfillment(of: [cancelled], timeout: 3)
        await expectEventually { controller == nil }
        gate.resolve(())
        await fulfillment(of: [returned], timeout: 3)
        await Task.yield()
        XCTAssertNil(host.window.attachedSheet)
        XCTAssertEqual(host.manager.wallets.count, 1)
    }

    func testReplacingAuthenticationRejectsLateResultsWithoutCancellingTheReplacement() async throws {
        for firstOperation in WalletOperationRecoveryHost.Operation.allCases {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let entered = expectation(description: "first authentication entered")
            let returned = expectation(description: "first authentication returned late")
            let cancelled = expectation(description: "first authentication cancelled")
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let replacement = HeldWalletAuthentication()
            defer { replacement.complete() }
            host.actions.authenticate = { _, reason, challenge in
                let operation: WalletOperationRecoveryHost.Operation = reason == .removeWallet ? .delete : .export
                if operation != firstOperation { return await replacement.run(challenge) }
                let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current }))
                return await withTaskCancellationHandler {
                    entered.fulfill()
                    await gate.wait()
                    returned.fulfill()
                    return grant
                } onCancel: {
                    cancelled.fulfill()
                }
            }
            let secondOperation: WalletOperationRecoveryHost.Operation = firstOperation == .export ? .delete : .export
            try await host.begin(firstOperation, waitingFor: entered)
            try await host.begin(secondOperation, waitingFor: replacement.entered)
            await fulfillment(of: [cancelled], timeout: 3)

            gate.resolve(())
            await fulfillment(of: [returned], timeout: 3)
            await Task.yield()

            XCTAssertEqual(replacement.cancellations, 0)
            XCTAssertFalse(host.didPerform(.delete))
            XCTAssertFalse(host.didPerform(.export))
            replacement.complete()
            await expectEventually(timeout: 5) { host.didPerform(secondOperation) }
            XCTAssertFalse(host.didPerform(firstOperation))
        }
    }

    func testCreatedWalletOffersBackupRetryWhenInitialAuthorizationIsUnavailable() async throws {
        for failingRead in [1, 2] {
            let failed = expectation(description: "New wallet reread after persistence")
            let host = try await WalletOperationRecoveryHost(newWalletReadStatus: { read, _, _ in
                guard read == failingRead else { return errSecSuccess }
                failed.fulfill()
                return errSecInteractionNotAllowed
            })
            defer { host.close() }
            let previousIDs = Set(host.manager.wallets.map(\.id))
            host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
            await fulfillment(of: [failed], timeout: 5)
            let created = try XCTUnwrap(host.manager.wallets.first { !previousIDs.contains($0.id) })
            XCTAssertNotNil(host.reader.walletData[created.id])
            XCTAssertTrue(host.manager.canExport(created))
            XCTAssertFalse(host.access.access.isLocked)
            await expectEventually { host.sheetContains(Strings.walletBackupFailed) }
            XCTAssertTrue(host.sheetContains(String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords)))
        }
    }

    func testInitialBackupDoesNotOfferRetryForARemovedOrReplacedWallet() async throws {
        for replaced in [false, true] {
            let changedID = Mutex<String?>(nil)
            let host = try await WalletOperationRecoveryHost(newWalletReadStatus: { read, reader, id in
                guard read == 1 else { return errSecSuccess }
                reader.walletData[id] = replaced ? WalletCoreProxyTestVectors.ownedMnemonicWalletJSON : nil
                reader.attributes = reader.walletData.keys.map { reader.walletAttributes(id: $0) }
                changedID.withLock { $0 = id }
                return errSecSuccess
            })
            defer { host.close() }
            let existing = try XCTUnwrap(host.manager.wallets.first)

            host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }

            await expectEventually(timeout: 5) {
                changedID.withLock { $0 != nil } && host.controller.addButton.isEnabled
            }
            let id = try XCTUnwrap(changedID.withLock { $0 })
            XCTAssertNotEqual(id, existing.id)
            XCTAssertEqual(host.manager.currentWallet(id: id)?.accounts, replaced ? existing.accounts : nil)
            XCTAssertFalse(host.sheetContains(String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords)))
            XCTAssertFalse(host.sheetContains(Strings.secretWords))
            XCTAssertFalse(host.access.access.isLocked)
        }
    }

    func testCopyReadFailureReportsFailureWithoutChangingClipboard() async throws {
        try await assertCopyFailure { host, wallet in
            host.reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed
        }
    }

    func testCopyReportsDecodeFailureAfterSuccessfulWalletReload() async throws {
        try await assertCopyDecodeFailure(inRecovery: false)
    }

    func testCopyReportsDecodeFailureWhenTheSameWalletRemainsRecoverable() async throws {
        try await assertCopyDecodeFailure(inRecovery: true)
    }

    func testRepeatedCopyDuringReloadCannotDismissThePendingFailure() async throws {
        try await assertCopyDecodeFailure(inRecovery: false, repeatDuringReload: true)
    }

    func testCopyDuringAutomaticRevalidationReportsItsDecodeFailure() async throws {
        try await assertCopyDuringAutomaticRevalidation(.decode)
    }

    func testCopyDuringAutomaticRevalidationReportsMissingPassword() async throws {
        try await assertCopyDuringAutomaticRevalidation(.missingPassword)
    }

    func testCredentialMismatchDuringAutomaticValidationRejectsCopyEvenAfterPasswordRestoration() async throws {
        try await assertRestoringPasswordCannotReviveCopy(duringAutomaticCheck: true)
    }

    func testMissingPasswordDuringDirectCopyRemainsTerminalAfterRestoration() async throws {
        try await assertRestoringPasswordCannotReviveCopy(duringAutomaticCheck: false)
    }

    private func assertRestoringPasswordCannotReviveCopy(duringAutomaticCheck: Bool) async throws {
        let checked = HeldWalletInventory()
        let host = try await WalletOperationRecoveryHost(afterPasswordRead: { checked.waitIfHeld() })
        defer { checked.release(); host.close() }
        let button = try await revealBackupCopyButton(in: host)
        let before = NSPasteboard.general.changeCount
        let reads = host.reader.walletReadCount
        checked.holdNextRead()
        host.reader.passwordData = duringAutomaticCheck ? Data("different password".utf8) : nil
        if duringAutomaticCheck {
            NotificationCenter.default.post(name: .walletsChanged, object: nil)
        } else {
            button.performClick(nil)
        }
        await fulfillment(of: [checked.entered], timeout: 5)
        if duringAutomaticCheck { button.performClick(nil) }
        XCTAssertFalse(button.isEnabled)
        NotificationCenter.default.post(name: .walletsChanged, object: nil)
        host.reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        checked.release()

        if duringAutomaticCheck {
            await expectEventually { host.window.attachedSheet == nil }
        } else {
            await expectEventually { host.sheetContains(Strings.copyFailed) }
        }
        XCTAssertEqual(host.reader.walletReadCount, reads + 1)
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
    }

    private enum AutomaticReadFailure: Sendable { case decode, missingPassword }

    private func assertCopyDuringAutomaticRevalidation(_ failure: AutomaticReadFailure) async throws {
        let automatic = HeldWalletInventory()
        let reads = Mutex<Int?>(nil)
        let host = try await WalletOperationRecoveryHost(walletReadStatus: {
            let first = reads.withLock { count in
                guard let previous = count else { return false }
                count = previous + 1
                return previous == 0
            }
            guard first else { return errSecSuccess }
            automatic.waitIfHeld()
            return failure == .decode ? errSecDecode : errSecSuccess
        })
        defer { automatic.release(); host.inventory.release(); host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let button = try await revealBackupCopyButton(in: host)
        let before = NSPasteboard.general.changeCount
        let revision = host.manager.repository.validity.snapshot.revision
        automatic.holdNextRead()
        reads.withLock { $0 = 0 }
        NotificationCenter.default.post(name: .walletsChanged, object: nil)
        await fulfillment(of: [automatic.entered], timeout: 5)
        XCTAssertTrue(button.isEnabled)
        XCTAssertFalse(host.didPerform(.export))

        switch failure {
        case .decode: host.inventory.holdNextRead()
        case .missingPassword: host.setStoredPassword(nil)
        }
        button.performClick(nil)
        XCTAssertFalse(button.isEnabled)
        automatic.release()
        if failure == .decode {
            await fulfillment(of: [host.inventory.entered], timeout: 5)
            XCTAssertEqual(reads.withLock { $0 }, 1)
            host.inventory.release()
        }

        await expectEventually { host.sheetContains(Strings.copyFailed) }
        if failure == .decode {
            XCTAssertEqual(reads.withLock { $0 }, 2)
        } else {
            XCTAssertEqual(host.manager.repository.validity.snapshot.revision, revision)
        }
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertFalse(host.access.access.isLocked)
    }

    private func assertCopyDecodeFailure(inRecovery: Bool, repeatDuringReload: Bool = false) async throws {
        let reads = Mutex<Int?>(nil)
        try await assertCopyFailure(inRecovery: inRecovery, repeatDuringReload: repeatDuringReload, walletReadStatus: {
            reads.withLock { count in
                guard let previous = count else { return errSecSuccess }
                count = previous + 1
                return previous == 0 ? errSecDecode : errSecSuccess
            }
        }) { _, _ in
            reads.withLock { $0 = 0 }
        }
        XCTAssertGreaterThanOrEqual(reads.withLock { $0 ?? 0 }, 2)
    }

    func testCopyReportsMalformedPasswordWithoutChangingClipboard() async throws {
        try await assertCopyFailure { host, _ in host.setStoredPassword(Data([0xff])) }
    }

    func testCopyReportsMissingPasswordWithoutChangingClipboard() async throws {
        try await assertCopyFailure { host, _ in host.setStoredPassword(nil) }
    }

    private func revealBackupCopyButton(in host: WalletOperationRecoveryHost) async throws -> NSButton {
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        func copyButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == Strings.copy { return button }
            return view.subviews.lazy.compactMap { copyButton(in: $0) }.first
        }
        let content = try XCTUnwrap(host.window.attachedSheet?.contentView)
        return try XCTUnwrap(copyButton(in: content))
    }

    private func assertCopyFailure(inRecovery: Bool = false, repeatDuringReload: Bool = false,
                                   walletReadStatus: @escaping @Sendable () -> OSStatus = { errSecSuccess },
                                   after change: (WalletOperationRecoveryHost, WalletSnapshot) -> Void) async throws {
        let host = try await WalletOperationRecoveryHost(walletReadStatus: walletReadStatus)
        defer { host.close() }
        if inRecovery {
            host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
            host.reader.walletData["broken"] = Data()
            await assertWalletReload(host.manager, succeeds: false)
            XCTAssertTrue(host.manager.offersWalletRecovery)
        }
        let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
        let button = try await revealBackupCopyButton(in: host)
        let before = NSPasteboard.general.changeCount
        let readCount = host.reader.walletReadCount
        change(host, wallet)
        NotificationCenter.default.post(name: .walletDisplayNamesChanged, object: nil)
        XCTAssertTrue(host.didPerform(.export))
        if repeatDuringReload { host.inventory.holdNextRead() }
        button.performClick(nil)
        if repeatDuringReload {
            await fulfillment(of: [host.inventory.entered], timeout: 5)
            XCTAssertFalse(button.isEnabled)
            XCTAssertFalse(host.didPerform(.export))
            button.performClick(nil)
            host.inventory.release()
        }
        await expectEventually { host.reader.walletReadCount > readCount && host.sheetContains(Strings.copyFailed) }
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
        XCTAssertEqual(host.manager.offersWalletRecovery, inRecovery)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertFalse(host.access.access.isLocked)
    }

    func testWalletCreationSurvivesLosingItsInitialBackupPresentation() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let existingIDs = Set(host.manager.wallets.map(\.id))
        host.inventory.holdNextRead()
        defer { host.inventory.release() }

        host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
        await fulfillment(of: [host.inventory.entered], timeout: 5)
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
        host.inventory.release()
        await expectEventually(timeout: 5) { host.manager.wallets.count == existingIDs.count + 1 }

        let created = try XCTUnwrap(host.manager.wallets.first { !existingIDs.contains($0.id) })
        XCTAssertNotNil(host.reader.walletData[created.id])
        XCTAssertFalse(host.access.access.isLocked)
        XCTAssertNil(host.window.attachedSheet)
        let authorization = await host.manager.takeInitialBackupAuthorization(wallet: created)
        XCTAssertNil(authorization)
    }

    func testWalletCreationRejectsOverlappingActionsUntilBackupDismissal() async throws {
        for startsEmpty in [false, true] {
            let host = try await WalletOperationRecoveryHost(startsEmpty: startsEmpty)
            defer { host.close() }
            let before = host.manager.wallets.count
            host.inventory.holdNextRead()
            defer { host.inventory.release() }
            host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
            await fulfillment(of: [host.inventory.entered], timeout: 5)
            XCTAssertFalse(host.controller.addButton.isEnabled)
            XCTAssertNotNil(host.controller.list.status)
            _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount"))
            _ = host.controller.perform(NSSelectorFromString("didClickImportAccount"))
            XCTAssertNil(NSApp.modalWindow)
            XCTAssertNil(host.window.attachedSheet)
            XCTAssertTrue(host.window.contentViewController === host.controller)
            if startsEmpty {
                let table = host.controller.tableView
                XCTAssertTrue(host.window.makeFirstResponder(table))
                try pressDownArrow(in: table, window: host.window)
                try pressKey("\r", keyCode: 36, in: table, window: host.window)
                XCTAssertNil(NSApp.modalWindow)
                XCTAssertNil(host.window.attachedSheet)
            } else {
                let header = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true) as? AccountsHeaderRowView)
                let menu = PopupRecordingMenu()
                menu.delegate = header
                header.titleButton.menu = menu
                var menuOpenCount = 0
                menu.onPopup = {
                    menuOpenCount += 1
                    for action in ["didClickEditAccounts:", "didClickEditName:", "didClickShowSecretWords:", "didClickRemoveWallet:"] {
                        XCTAssertEqual(menu.items.first { $0.action == NSSelectorFromString(action) }?.isEnabled, false, action)
                    }
                }
                header.showMenu()
                NotificationCenter.default.post(name: .walletsLoadStateChanged, object: host.manager, userInfo: nil)
                XCTAssertTrue(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: false) === header)
                header.showMenu()
                XCTAssertEqual(menuOpenCount, 2)
                menu.onPopup = nil
                let accountMenu = try XCTUnwrap(host.controller.menuForRow(1))
                XCTAssertTrue(try XCTUnwrap(accountMenu.items.first { $0.action == NSSelectorFromString("didClickCopyAddress:") }).isEnabled)
                for action in ["didClickEditAccountName:", "didClickShowKey:", "didClickShowSpecificPrivateKey:", "didClickRemoveAccount:"] {
                    XCTAssertEqual(accountMenu.items.first { $0.action == NSSelectorFromString(action) }?.isEnabled, false, action)
                }
                host.controller.didClickEditAccounts(sender: header)
                XCTAssertTrue(host.window.contentViewController === host.controller)
            }
            host.inventory.release()
            await expectEventually(timeout: 5) { host.sheetContains(Strings.secretWords) }
            XCTAssertEqual(host.manager.wallets.count, before + 1)
            XCTAssertFalse(host.controller.addButton.isEnabled)
            let sheet = try XCTUnwrap(host.window.attachedSheet)
            host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            await expectEventually { host.controller.addButton.isEnabled }
            XCTAssertNil(host.controller.list.status)
        }
    }

    func testRenameFailureDuringCreationWarningWaitsForCancelOrBackup() async throws {
        try await checkRenameFailureDuringWarning(creating: true)
    }

    func testRenameFailureDuringExportWarningWaitsForCancelOrBackup() async throws {
        try await checkRenameFailureDuringWarning(creating: false)
    }

    private func checkRenameFailureDuringWarning(creating: Bool) async throws {
        for confirm in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let before = host.manager.wallets.count
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let failed = Mutex(false)
            host.controller.saveName(for: try XCTUnwrap(host.manager.wallets.first)) { _ in
                await gate.wait()
                failed.withLock { $0 = true }
                throw CocoaError(.fileWriteUnknown)
            }

            let showWarning: @MainActor () -> Void
            if creating {
                showWarning = { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
            } else {
                let showKey = NSSelectorFromString("didClickShowKey:")
                let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == showKey })
                showWarning = { _ = host.controller.perform(showKey, with: item) }
            }
            let dismissed = expectation(description: "Backup warning dismissed")
            let deadline = ContinuousClock.now + .seconds(3)
            let respond = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    gate.resolve(())
                    guard failed.withLock({ $0 }) || ContinuousClock.now >= deadline else { return }
                    XCTAssertTrue(failed.withLock { $0 })
                    XCTAssertNil(host.window.attachedSheet)
                    let warning = NSApp.modalWindow
                    NSApp.stopModal(withCode: confirm ? .alertFirstButtonReturn : .alertSecondButtonReturn)
                    warning?.orderOut(nil)
                    host.window.makeKeyAndOrderFront(nil)
                }
            }
            RunLoop.main.add(respond, forMode: .modalPanel)
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    showWarning()
                    dismissed.fulfill()
                }
            }
            await fulfillment(of: [dismissed], timeout: 5)
            respond.invalidate()
            if confirm {
                if !creating {
                    await fulfillment(of: [host.authentication.entered], timeout: 3)
                    XCTAssertNil(host.window.attachedSheet)
                    host.authentication.complete()
                }
                await expectEventually(timeout: 5) { host.sheetContains(Strings.secretWords) }
                host.window.endSheet(try XCTUnwrap(host.window.attachedSheet), returnCode: .alertFirstButtonReturn)
            }
            await expectEventually { host.sheetContains(Strings.failedToSaveName) }
            XCTAssertEqual(host.manager.wallets.count, before + (creating && confirm ? 1 : 0))
            XCTAssertTrue(host.controller.addButton.isEnabled)
        }
    }

    func testPendingRenameFailureWaitsForInitialBackupAndRetiresOnLock() async throws {
        for lock in [false, true] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let started = expectation(description: "Saving name")
            let failed = expectation(description: "Rename failed")
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            host.controller.saveName(for: wallet) { _ in
                started.fulfill()
                await gate.wait()
                XCTAssertFalse(Task.isCancelled)
                failed.fulfill()
                throw CocoaError(.fileWriteUnknown)
            }
            await fulfillment(of: [started], timeout: 3)
            XCTAssertTrue(host.controller.addButton.isEnabled)
            let before = host.manager.wallets.count
            host.inventory.holdNextRead()
            defer { host.inventory.release() }
            host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
            await fulfillment(of: [host.inventory.entered], timeout: 5)
            let unexpectedModal = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let modal = NSApp.modalWindow else { return }
                    XCTFail("An application modal interrupted wallet creation")
                    NSApp.stopModal(withCode: .abort)
                    modal.orderOut(nil)
                }
            }
            defer { unexpectedModal.invalidate() }
            RunLoop.main.add(unexpectedModal, forMode: .modalPanel)
            gate.resolve(())
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertNil(host.window.attachedSheet)
            XCTAssertTrue(host.window.isKeyWindow)
            host.inventory.release()
            await expectEventually(timeout: 5) { host.sheetContains(Strings.secretWords) }
            XCTAssertEqual(host.manager.wallets.count, before + 1)
            XCTAssertFalse(host.controller.addButton.isEnabled)
            let backup = try XCTUnwrap(host.window.attachedSheet)
            if lock {
                host.access.access.lock(reason: .idle)
                await expectEventually { host.window.attachedSheet == nil }
                XCTAssertTrue(host.window.contentViewController is WalletLockedViewController)
            } else {
                host.window.endSheet(backup, returnCode: .alertFirstButtonReturn)
                await expectEventually { host.sheetContains(Strings.failedToSaveName) }
                XCTAssertTrue(host.controller.addButton.isEnabled)
                let error = try XCTUnwrap(host.window.attachedSheet)
                host.window.endSheet(error, returnCode: .alertFirstButtonReturn)
                await expectEventually { host.window.attachedSheet == nil }
            }
        }
    }

    func testInitialBackupExportKeepsCreationBusyAfterWalletWasSaved() async throws {
        let export = HeldWalletInventory()
        export.holdNextRead()
        defer { export.release() }
        let host = try await WalletOperationRecoveryHost(newWalletReadStatus: { read, _, _ in
            if read == 2 { export.waitIfHeld() }
            return errSecSuccess
        })
        defer { host.close() }
        let before = host.manager.wallets.count
        host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
        await fulfillment(of: [export.entered], timeout: 5)
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        XCTAssertFalse(host.controller.addButton.isEnabled)
        XCTAssertNil(host.window.attachedSheet)
        _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount"))
        let header = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true))
        host.controller.didClickEditAccounts(sender: header)
        XCTAssertTrue(host.window.contentViewController === host.controller)
        XCTAssertNil(NSApp.modalWindow)
        export.release()
        await expectEventually(timeout: 5) { host.sheetContains(Strings.secretWords) }
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        let sheet = try XCTUnwrap(host.window.attachedSheet)
        host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await expectEventually { host.controller.addButton.isEnabled }
        let restoredHeader = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true))
        host.controller.didClickEditAccounts(sender: restoredHeader)
        XCTAssertTrue(host.window.contentViewController is EditAccountsViewController)
    }

    func testCreationRemainsBusyWhenItsRevealEndsBeforeItsMutation() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let before = host.manager.wallets.count
        host.inventory.holdNextRead()
        defer { host.inventory.release() }
        host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
        await fulfillment(of: [host.inventory.entered], timeout: 5)
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
        XCTAssertFalse(host.controller.addButton.isEnabled)
        _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount"))
        XCTAssertNil(NSApp.modalWindow)
        host.inventory.release()
        await expectEventually(timeout: 5) { host.manager.wallets.count == before + 1 && host.controller.addButton.isEnabled }
        XCTAssertNil(host.window.attachedSheet)
    }

    func testCreationFailureRestoresControlsAndAllowsExplicitRetry() async throws {
        let addStatus = Mutex<OSStatus>(errSecIO)
        let host = try await WalletOperationRecoveryHost(addStatus: { addStatus.withLock { $0 } })
        defer { host.close() }
        let before = host.manager.wallets.count
        host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
        await expectEventually(timeout: 5) { host.sheetContains(Strings.somethingWentWrong) }
        XCTAssertEqual(host.manager.wallets.count, before)
        XCTAssertTrue(host.controller.addButton.isEnabled)
        XCTAssertNil(host.controller.list.status)
        let error = try XCTUnwrap(host.window.attachedSheet)
        host.window.endSheet(error)
        error.orderOut(nil)
        host.window.makeKeyAndOrderFront(nil)
        await expectEventually { host.window.attachedSheet == nil && host.window.isKeyWindow }
        addStatus.withLock { $0 = errSecSuccess }
        host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
        await expectEventually(timeout: 5) { host.sheetContains(Strings.secretWords) }
        XCTAssertEqual(host.manager.wallets.count, before + 1)
    }

    func testClosingOrLockingDuringInitialExportPreservesCreatedWallet() async throws {
        for lock in [false, true] {
            let export = HeldWalletInventory()
            export.holdNextRead()
            defer { export.release() }
            let host = try await WalletOperationRecoveryHost(newWalletReadStatus: { read, _, _ in
                if read == 2 { export.waitIfHeld() }
                return errSecSuccess
            })
            defer { host.close() }
            let previousIDs = Set(host.manager.wallets.map(\.id))
            host.confirmWarning { _ = host.controller.perform(NSSelectorFromString("didClickCreateAccount")) }
            await fulfillment(of: [export.entered], timeout: 5)
            let created = try XCTUnwrap(host.manager.wallets.first { !previousIDs.contains($0.id) })
            if lock { host.access.access.lock(reason: .systemSleep) }
            else { host.window.close() }
            export.release()
            await assertWalletReload(host.manager)
            XCTAssertNotNil(host.reader.walletData[created.id])
            XCTAssertTrue(host.manager.wallets.contains { $0.id == created.id })
            XCTAssertNil(host.window.attachedSheet)
            XCTAssertFalse(host.window.contentViewController === host.controller)
        }
    }

    func testPendingAuthenticationSurvivesSuccessfulForegroundReload() async throws {
        for operation in WalletOperationRecoveryHost.Operation.allCases {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            try await host.begin(operation)
            host.inventory.holdNextRead()
            let reload = Task { await host.manager.reloadFromStore() }
            defer { reload.cancel(); host.inventory.release() }
            await fulfillment(of: [host.inventory.entered], timeout: 3)
            XCTAssertEqual(host.manager.loadState, .ready)
            XCTAssertEqual(host.authentication.cancellations, 0)

            host.inventory.release()
            let loaded = await reload.value
            XCTAssertTrue(loaded)
            XCTAssertEqual(host.authentication.cancellations, 0)
            host.authentication.complete()

            await expectEventually(timeout: 5) { host.didPerform(operation) }
            XCTAssertEqual(host.authentication.cancellations, 0)
        }
    }

    func testSuccessfulAuthenticationWaitsForTheForegroundReloadBeforeExportOrDelete() async throws {
        for operation in WalletOperationRecoveryHost.Operation.allCases {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            try await host.begin(operation)
            host.inventory.holdNextRead()
            let reload = Task { await host.manager.reloadFromStore() }
            defer { reload.cancel(); host.inventory.release() }
            await fulfillment(of: [host.inventory.entered], timeout: 3)

            host.authentication.complete()
            await fulfillment(of: [host.authentication.returned], timeout: 3)
            for _ in 0..<3 { await Task.yield() }
            XCTAssertEqual(host.manager.loadState, .ready)
            XCTAssertFalse(host.didPerform(operation))
            XCTAssertEqual(host.authentication.cancellations, 0)

            host.inventory.release()
            let loaded = await reload.value
            XCTAssertTrue(loaded)
            await expectEventually(timeout: 5) { host.didPerform(operation) }
            XCTAssertEqual(host.authentication.cancellations, 0)
        }
    }

    func testFailedForegroundReloadOrLockRetiresAuthenticationWithoutExportOrDelete() async throws {
        for operation in WalletOperationRecoveryHost.Operation.allCases {
            for lock in [false, true] {
                let host = try await WalletOperationRecoveryHost()
                defer { host.close() }
                try await host.begin(operation)
                host.inventory.holdNextRead()
                if !lock { host.reader.attributesStatus = errSecInteractionNotAllowed }
                let reload = Task { await host.manager.reloadFromStore() }
                defer { reload.cancel(); host.inventory.release() }
                await fulfillment(of: [host.inventory.entered], timeout: 3)
                if lock { host.access.access.lock(reason: .systemSleep) }
                else { host.inventory.release() }
                await fulfillment(of: [host.authentication.cancelled], timeout: 3)
                host.authentication.complete()
                await fulfillment(of: [host.authentication.returned], timeout: 3)
                host.inventory.release()
                _ = await reload.value
                host.reader.attributesStatus = errSecSuccess
                await assertWalletReload(host.manager)

                XCTAssertEqual(host.authentication.cancellations, 1)
                XCTAssertFalse(host.didPerform(operation))
                XCTAssertEqual(host.manager.wallets.count, 1)
            }
        }
    }

    func testInitialReadFailureOffersRetryBeforeEmptyWalletActions() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = try managementController(manager: manager)
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }

        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertNotNil(controller.list.status)
        XCTAssertTrue(controller.list.status?.canRetry == true)
        _ = controller.perform(NSSelectorFromString("didClickImportAccount"))
        XCTAssertTrue(window.contentViewController === controller)

        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.tableView.numberOfRows == 2 }

        XCTAssertNil(controller.list.status)
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
    }

    func testFailedRefreshPreservesCachedRowsAndAllowsOnlyPublicAccountActions() async throws {
        let reader = KeychainCopyMatchingStub()
        let data = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        let ids = (0..<12).map { "cached-wallet-\($0)" }
        reader.attributes = ids.map { reader.walletAttributes(id: $0) }
        reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, data) })
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        var openedURLs = [URL]()
        let controller = try managementController(manager: manager, openExplorer: { openedURLs.append($0) })
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let rows = controller.tableView.numberOfRows
        controller.tableView.scrollRowToVisible(rows - 1)
        let origin = controller.tableView.enclosingScrollView?.contentView.bounds.origin

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)

        XCTAssertEqual(controller.tableView.numberOfRows, rows)
        XCTAssertEqual(controller.tableView.enclosingScrollView?.contentView.bounds.origin, origin)
        XCTAssertFalse(controller.addButton.isEnabled)
        XCTAssertTrue(controller.list.status?.canRetry == true)
        let menu = try XCTUnwrap(controller.menuForRow(1))
        let copy = NSSelectorFromString("didClickCopyAddress:")
        let explore = NSSelectorFromString("didClickViewOnExplorer:")
        let copyItem = try XCTUnwrap(menu.items.first { $0.action == copy })
        let explorerItem = try XCTUnwrap(menu.items.first { $0.action == explore })
        XCTAssertTrue(copyItem.isEnabled)
        XCTAssertTrue(explorerItem.isEnabled)
        _ = controller.perform(copy, with: copyItem)
        _ = controller.perform(explore, with: explorerItem)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), manager.wallets.first?.accounts.first?.address)
        XCTAssertEqual(openedURLs.count, 1)
        XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("didClickShowKey:") }).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("didClickEditAccountName:") }).isEnabled)

        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.addButton.isEnabled }
        XCTAssertEqual(controller.tableView.numberOfRows, rows)
        XCTAssertNil(controller.list.status)
    }

    func testCorruptRefreshRemovesCachedRowsAndInvalidatesRetainedCopyActions() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let copy = NSSelectorFromString("didClickCopyAddress:")
        let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == copy })
        host.reader.walletData[wallet.id] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertEqual(host.manager.loadState, .failed(.corrupt))
        XCTAssertEqual(host.controller.tableView.numberOfRows, 0)
        let changeCount = NSPasteboard.general.changeCount
        _ = host.controller.perform(copy, with: item)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)

        host.inventory.holdNextRead()
        defer { host.inventory.release() }
        host.controller.retryWalletLoad()
        await fulfillment(of: [host.inventory.entered], timeout: 3)
        XCTAssertEqual(host.controller.tableView.numberOfRows, 0)
        host.reader.attributesStatus = errSecInteractionNotAllowed
        host.inventory.release()
        await expectEventually { host.manager.loadState == .failed(.unavailable) }
        XCTAssertEqual(host.controller.tableView.numberOfRows, 0)
        _ = host.controller.perform(copy, with: item)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)
    }

    func testExternalDeletionWithFailedRefreshRejectsRetainedPublicAccountActions() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let copy = NSSelectorFromString("didClickCopyAddress:")
        let explore = NSSelectorFromString("didClickViewOnExplorer:")
        let menu = try XCTUnwrap(host.controller.menuForRow(1))
        let copyItem = try XCTUnwrap(menu.items.first { $0.action == copy })
        let explorerItem = try XCTUnwrap(menu.items.first { $0.action == explore })
        var openedURLs = [URL]()
        host.actions.openExplorer = { openedURLs.append($0) }
        let rows = host.controller.tableView.numberOfRows
        host.reader.attributes = []
        host.reader.walletData = [:]
        host.reader.attributesStatus = errSecInteractionNotAllowed
        let changeCount = NSPasteboard.general.changeCount

        let refresh = host.manager.handleExternalWalletStoreChange()
        _ = host.controller.perform(copy, with: copyItem)
        _ = host.controller.perform(explore, with: explorerItem)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)
        XCTAssertTrue(openedURLs.isEmpty)
        await refresh.value

        XCTAssertEqual(host.manager.loadState, .failed(.unavailable))
        XCTAssertEqual(host.controller.tableView.numberOfRows, rows)
        _ = host.controller.perform(copy, with: copyItem)
        _ = host.controller.perform(explore, with: explorerItem)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)
        XCTAssertTrue(openedURLs.isEmpty)
        let refreshedMenu = try XCTUnwrap(host.controller.menuForRow(1))
        for action in [copy, explore] {
            XCTAssertFalse(try XCTUnwrap(refreshedMenu.items.first { $0.action == action }).isEnabled)
        }

        host.reader.attributesStatus = errSecSuccess
        await assertWalletReload(host.manager)
        XCTAssertTrue(host.manager.walletsForDisplay.isEmpty)
        _ = host.controller.perform(copy, with: copyItem)
        _ = host.controller.perform(explore, with: explorerItem)
        XCTAssertEqual(NSPasteboard.general.changeCount, changeCount)
        XCTAssertTrue(openedURLs.isEmpty)
    }

    func testColdCorruptStoreShowsHealthyWalletWithBackupAndPublicActions() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributes = ["broken", "healthy"].map { reader.walletAttributes(id: $0) }
        reader.walletData = ["broken": Data(), "healthy": WalletCoreProxyTestVectors.walletCoreJSONPrivateKeyFixture]
        let inventory = HeldWalletInventory()
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            inventory.waitIfHeld()
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager, succeeds: false)
        let controller = try managementController(manager: manager)
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }

        XCTAssertEqual(controller.tableView.numberOfRows, 2)
        XCTAssertFalse(controller.addButton.isEnabled)
        let menu = try XCTUnwrap(controller.menuForRow(1))
        XCTAssertTrue(try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("didClickShowKey:") }).isEnabled)
        XCTAssertTrue(try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("didClickEditAccountName:") }).isEnabled)
        XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("didClickRemoveWallet:") }).isEnabled)
        let message = Array(repeating: Strings.walletRecoveryAvailable, count: 2).joined(separator: "\n")
        controller.list.status = WalletListStatus(message: message, showsRetry: true, canRetry: true)
        controller.view.layoutSubtreeIfNeeded()
        let scroll = controller.list.scroll.frameInWallet(controller.view)
        XCTAssertGreaterThan(scroll.minY - 70, 64)
        XCTAssertGreaterThan(scroll.height, 0)

        inventory.holdNextRead()
        defer { inventory.release() }
        controller.retryWalletLoad()
        await fulfillment(of: [inventory.entered], timeout: 3)
        XCTAssertTrue(controller.list.status?.showsProgress == true)
        XCTAssertFalse(controller.list.status?.canRetry == true)
        let retryMenu = try XCTUnwrap(controller.menuForRow(1))
        XCTAssertTrue(try XCTUnwrap(retryMenu.items.first { $0.action == NSSelectorFromString("didClickShowKey:") }).isEnabled)
        inventory.release()
        await expectEventually { controller.list.status?.canRetry == true && controller.list.status?.showsProgress == false }
    }

    func testNameConfirmationAllowsTheHealthyWalletInACorruptCatalog() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        var saved: String?
        host.controller.presentNameEditor(for: wallet, initialName: nil, placeholder: Strings.multicoinWallet) { saved = $0 }
        let sheet = try XCTUnwrap(host.window.attachedSheet)
        let field = try XCTUnwrap(sheet.contentView.flatMap { editableField(in: $0) })
        field.stringValue = "Savings"
        host.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        await expectEventually { saved == "Savings" && host.window.attachedSheet == nil }
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertFalse(host.controller.addButton.isEnabled)
        let remove = NSSelectorFromString("didClickRemoveAccount:")
        XCTAssertFalse(try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == remove }).isEnabled)
    }

    func testManualBackupReportsMalformedOrMissingPasswordAfterUnlock() async throws {
        for password in [Data([0xff]), nil] {
            let host = try await WalletOperationRecoveryHost()
            defer { host.close() }
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            let showKey = NSSelectorFromString("didClickShowKey:")
            let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == showKey })
            let reads = host.reader.passwordReadCount
            host.setStoredPassword(password)
            host.confirmWarning { _ = host.controller.perform(showKey, with: item) }

            await expectEventually { host.sheetContains(Strings.walletBackupFailed) }
            XCTAssertGreaterThan(host.reader.passwordReadCount, reads)
            XCTAssertFalse(host.didPerform(.export))
            XCTAssertTrue(host.manager.canExport(wallet))
            XCTAssertFalse(host.access.access.isLocked)
        }
    }

    func testManualBackupReportsCredentialReadFailureAfterAuthentication() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let authenticated = expectation(description: "Backup grant issued")
        host.actions.authenticate = { _, _, challenge in
            let status = Mutex(WalletCredentialIdentity.Status.current)
            let grant = challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { status.withLock { $0 } }))
            XCTAssertNotNil(grant)
            status.withLock { $0 = .unavailable }
            authenticated.fulfill()
            return grant
        }

        try await host.begin(.export, waitingFor: authenticated)
        await expectEventually { host.sheetContains(Strings.walletBackupFailed) }
        XCTAssertFalse(host.didPerform(.export))
    }

    func testRecoveryBackupReportsWalletReadFailureBeforeAndAfterAuthentication() async throws {
        try await assertRecoveryBackupReadFailure(transientDecode: false)
    }

    func testRecoveryBackupReportsTransientDecodeFailureBeforeAndAfterAuthentication() async throws {
        try await assertRecoveryBackupReadFailure(transientDecode: true)
    }

    private func assertRecoveryBackupReadFailure(transientDecode: Bool) async throws {
        for alreadyAuthenticated in [false, true] {
            let failNext = Mutex(false)
            let host = try await WalletOperationRecoveryHost(walletReadStatus: {
                failNext.withLock { fail in
                    defer { fail = false }
                    return fail ? errSecDecode : errSecSuccess
                }
            })
            defer { host.close() }
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
            host.reader.walletData["broken"] = Data()
            await assertWalletReload(host.manager, succeeds: false)
            XCTAssertTrue(host.manager.offersWalletRecovery)
            let showKey = NSSelectorFromString("didClickShowKey:")
            let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == showKey })
            XCTAssertTrue(item.isEnabled)

            if alreadyAuthenticated { try await host.begin(.export) }
            if transientDecode { failNext.withLock { $0 = true } }
            else { host.reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed }
            let reads = host.reader.walletReadCount
            if alreadyAuthenticated { host.authentication.complete() }
            else { host.confirmWarning { _ = host.controller.perform(showKey, with: item) } }

            await expectEventually { host.reader.walletReadCount > reads }
            XCTAssertTrue(host.manager.canExport(wallet))
            func containsFailure(_ view: NSView) -> Bool {
                (view as? NSTextField)?.stringValue == Strings.walletBackupFailed || view.subviews.contains(where: containsFailure)
            }
            await expectEventually { host.window.attachedSheet?.contentView.map(containsFailure) == true }
            XCTAssertFalse(host.didPerform(.export))
        }
    }

    func testRecoveryBackupReportsFailureDuringFinalPresentationValidation() async throws {
        try await assertRecoveryPresentationFailure(errSecInteractionNotAllowed)
    }

    func testFinalDisplayDecodeFailureKeepsRecoverableWalletWhenInventoryIsUnavailable() async throws {
        try await assertRecoveryPresentationFailure(errSecDecode)
    }

    private func assertRecoveryPresentationFailure(_ status: OSStatus) async throws {
        let reads = Mutex<Int?>(nil)
        let failed = expectation(description: "Final wallet validation read failed")
        let host = try await WalletOperationRecoveryHost(walletReadStatus: {
            reads.withLock { reads in
                guard let count = reads else { return errSecSuccess }
                reads = count + 1
                if count == 2 {
                    failed.fulfill()
                    return status
                }
                return errSecSuccess
            }
        })
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(host.manager.offersWalletRecovery)

        try await host.begin(.export)
        if status == errSecDecode { host.reader.attributesStatus = errSecIO }
        reads.withLock { $0 = 0 }
        host.authentication.complete()
        await fulfillment(of: [failed], timeout: 5)
        await expectEventually { host.sheetContains(Strings.walletBackupFailed) }
        XCTAssertTrue(host.manager.offersWalletRecovery)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertFalse(host.didPerform(.export))
    }

    func testRecoveryBackupReportsReadFailureWhenRecheckingAMismatchedMnemonic() async throws {
        let reads = Mutex<Int?>(nil)
        let host = try await WalletOperationRecoveryHost(walletReadStatus: {
            reads.withLock { count in
                guard let previous = count else { return errSecSuccess }
                count = previous + 1
                return previous == 1 ? errSecInteractionNotAllowed : errSecSuccess
            }
        })
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.reader.walletData[wallet.id] = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(host.manager.offersWalletRecovery)

        try await host.begin(.export)
        reads.withLock { $0 = 0 }
        host.authentication.complete()
        await expectEventually { host.sheetContains(Strings.walletBackupFailed) }
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertFalse(host.didPerform(.export))
    }

    func testAccountlessRecoveryReplacementRequiresReopeningTheBackupWarning() async throws {
        let records = try accountlessRecoveryWalletRecords()
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let owner = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        owner.approvalPeer = PeerMeta(title: "wallet.example")
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        host.reader.walletData[id] = records.original
        await assertWalletReload(host.manager, succeeds: false)
        let original = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertTrue(original.accounts.isEmpty)
        let table = host.controller.tableView
        host.controller.didClickShowSecretWords(sender: try XCTUnwrap(table.rowView(atRow: 0, makeIfNecessary: true)))
        let warning = try XCTUnwrap(host.window.attachedSheet)
        let confirmation = try XCTUnwrap(warning.defaultButtonCell)
        XCTAssertTrue(confirmation.isEnabled)

        host.reader.walletData[id] = records.replacement
        await assertWalletReload(host.manager, succeeds: false)

        let replacement = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertTrue(replacement.accounts.isEmpty)
        XCTAssertFalse(confirmation.isEnabled)
        XCTAssertTrue(host.window.attachedSheet === warning)
        host.window.endSheet(warning, returnCode: .cancel)
        warning.orderOut(nil)
        await expectEventually { host.window.attachedSheet == nil }
        host.controller.didClickShowSecretWords(sender: try XCTUnwrap(table.rowView(atRow: 0, makeIfNecessary: true)))
        let fresh = try XCTUnwrap(host.window.attachedSheet)
        XCTAssertFalse(fresh === warning)
        XCTAssertTrue(try XCTUnwrap(fresh.defaultButtonCell).isEnabled)
    }

    func testOpenBackupWarningTracksTheSelectedWallet() async throws {
        let host = try await WalletOperationRecoveryHost()
        defer { host.close() }
        let windowController = try XCTUnwrap(host.window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let showKey = NSSelectorFromString("didClickShowKey:")
        let item = try XCTUnwrap(host.controller.menuForRow(1)?.items.first { $0.action == showKey })
        _ = host.controller.perform(showKey, with: item)
        let sheet = try XCTUnwrap(host.window.attachedSheet)
        let confirm = try XCTUnwrap(sheet.defaultButtonCell)
        XCTAssertEqual(confirm.title, Strings.iUnderstandTheRisks)
        XCTAssertTrue(confirm.isEnabled)

        let data = try XCTUnwrap(host.reader.walletData[wallet.id])
        host.reader.attributes.append(host.reader.walletAttributes(id: "sibling"))
        host.reader.walletData["sibling"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(confirm.isEnabled)

        host.reader.walletData["sibling"] = data
        host.reader.walletData[wallet.id] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(host.manager.canExportWallets)
        XCTAssertFalse(confirm.isEnabled)

        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        changed["address"] = String(repeating: "0", count: 40)
        host.reader.walletData[wallet.id] = try JSONSerialization.data(withJSONObject: changed)
        await assertWalletReload(host.manager)
        XCTAssertFalse(confirm.isEnabled)
    }

    func testRetiredWalletListDoesNotResumeLoadingOrPublishRows() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = try managementController(manager: manager)
        controller.retire()
        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await Task.yield()
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        await assertWalletReload(manager)
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
    }

    func testOrdinaryWalletCloseStillFencesRetainedActions() async throws {
        let controller = try managementController(manager: try await accountSelectionWalletsManager())
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let menu = TrackingMenu()
        controller.addButton.menu = menu

        window.close()
        window.close()
        _ = controller.perform(NSSelectorFromString("didClickImportAccount"))

        XCTAssertFalse(controller is any NativeApprovalReviewTeardown)
        XCTAssertNil(window.contentViewController)
        XCTAssertTrue(controller.view.isHidden)
        XCTAssertEqual(menu.cancellationCount, 1)
    }

    func testWalletListHidesApprovalControls() async throws {
        let controller = AccountsListViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()), services: .testing())
        _ = controller.view

        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.list.scroll.frameInWallet(controller.view).maxY, controller.view.bounds.height, accuracy: 1)
        XCTAssertFalse(controller.responds(to: NSSelectorFromString("selectNetwork")))
    }

    func testWalletListKeyboardSelectionOpensMenuAndAllowsNextClick() async throws {
        let controller = AccountsListViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()),
                                                    services: .testing(wallets: try await accountSelectionWalletsManager()))
        _ = controller.view
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = try XCTUnwrap(controller.tableView)
        XCTAssertTrue(window.makeFirstResponder(table))
        let menu = PopupRecordingMenu()
        menu.delegate = controller
        table.menu = menu
        let opened = [
            expectation(description: "initial click menu"),
            expectation(description: "keyboard menu"),
            expectation(description: "subsequent click menu")
        ]
        var rows = [Int]()
        menu.onPopup = { [weak table] in
            rows.append(table?.selectedRow ?? -1)
            if rows.count <= opened.count {
                opened[rows.count - 1].fulfill()
            }
        }

        try clickAccountRow(2, in: controller.tableView, window: window)
        await fulfillment(of: [opened[0]], timeout: 1)
        XCTAssertTrue(menu.sourceView === table)
        XCTAssertTrue(table.rect(ofRow: 2).contains(menu.anchor))
        try pressDownArrow(in: table, window: window)
        await fulfillment(of: [opened[1]], timeout: 1)
        XCTAssertTrue(menu.sourceView === table)
        let first = table.rect(ofRow: 1)
        XCTAssertEqual(menu.anchor, NSPoint(x: first.midX, y: first.midY))
        XCTAssertEqual(table.selectedRow, -1)

        try clickAccountRow(3, in: controller.tableView, window: window)
        await fulfillment(of: [opened[2]], timeout: 1)
        XCTAssertEqual(rows, [2, 1, 3])
        XCTAssertEqual(table.selectedRow, -1)
    }

    func testWalletListPendingMenuDoesNotOpenAfterSelectionClears() async throws {
        let controller = AccountsListViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()),
                                                    services: .testing(wallets: try await accountSelectionWalletsManager()))
        _ = controller.view
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = try XCTUnwrap(controller.tableView)
        XCTAssertTrue(window.makeFirstResponder(table))
        let menu = PopupRecordingMenu()
        menu.delegate = controller
        table.menu = menu
        let opened = expectation(description: "cancelled menu stays closed")
        opened.isInverted = true
        menu.onPopup = { opened.fulfill() }

        try pressDownArrow(in: table, window: window)
        XCTAssertEqual(table.selectedRow, 1)
        table.deselectAll(nil)

        await fulfillment(of: [opened], timeout: 0.1)
        XCTAssertEqual(table.selectedRow, -1)
    }

    func testEmptyWalletOptionsSupportKeyboardAndMouseImport() async throws {
        let reader = KeychainCopyMatchingStub()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        for useKeyboard in [true, false] {
            let controller = try managementController(manager: manager)
            let window = accountSelectionWindow(controller: controller)
            defer { window.close() }
            let table = try XCTUnwrap(controller.tableView)
            XCTAssertTrue(window.makeFirstResponder(table))

            try pressDownArrow(in: table, window: window)
            XCTAssertEqual(table.selectedRow, 0)
            try pressDownArrow(in: table, window: window)
            XCTAssertEqual(table.selectedRow, 1)
            try pressKey("\u{f700}", keyCode: 126, in: table, window: window)
            XCTAssertEqual(table.selectedRow, 0)
            XCTAssertTrue(window.contentViewController === controller)
            XCTAssertNil(window.attachedSheet)

            if useKeyboard {
                try pressDownArrow(in: table, window: window)
                try pressKey(" ", keyCode: 49, in: table, window: window)
            } else {
                try clickAccountRow(1, in: controller.tableView, window: window)
            }
            XCTAssertTrue(window.contentViewController is ImportViewController)
            XCTAssertTrue(manager.wallets.isEmpty)
        }
    }

    func testEmptyWalletCreateCanBeActivatedWithReturn() async throws {
        let reader = KeychainCopyMatchingStub()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let controller = try managementController(manager: manager)
        let window = accountSelectionWindow(controller: controller)
        let windowController = try XCTUnwrap(window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        defer { windowController.close() }
        let table = try XCTUnwrap(controller.tableView)
        XCTAssertTrue(window.makeFirstResponder(table))

        try pressDownArrow(in: table, window: window)
        try pressKey("\r", keyCode: 36, in: table, window: window)
        XCTAssertEqual(table.selectedRow, -1)
        let confirmation = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(manager.wallets.isEmpty)
        window.endSheet(confirmation, returnCode: .alertSecondButtonReturn)
        confirmation.orderOut(nil)
    }

    func testWalletListCancelledDragClearsSelectionAndAllowsNextClick() async throws {
        let controller = AccountsListViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()),
                                                    services: .testing(wallets: try await accountSelectionWalletsManager()))
        _ = controller.view
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = try XCTUnwrap(controller.tableView)
        let menu = PopupRecordingMenu()
        menu.delegate = controller
        table.menu = menu

        for (destination, nextRow) in [(2, 3), (0, 2)] {
            let opened = expectation(description: "menu after cancelled drag to row \(destination)")
            var rows = [Int]()
            menu.onPopup = { [weak table] in
                rows.append(table?.selectedRow ?? -1)
                opened.fulfill()
            }

            try clickAccountRow(1, endingAt: destination, in: controller.tableView, window: window)
            XCTAssertEqual(table.selectedRow, -1)
            XCTAssertTrue(rows.isEmpty)

            try clickAccountRow(nextRow, in: controller.tableView, window: window)
            await fulfillment(of: [opened], timeout: 1)
            XCTAssertEqual(rows, [nextRow])
            XCTAssertEqual(table.selectedRow, -1)
        }
    }

    func testAccountHeaderTeardownCancelsItsMenu() async {
        let row = AccountsHeaderRowView()
        let menu = TrackingMenu()
        row.titleButton.menu = menu

        row.cancelMenuTracking()

        XCTAssertEqual(menu.cancellationCount, 1)
    }

}

@MainActor
private final class HeaderActionRecorder: AccountsHeaderDelegate {
    var actions = [String]()
    func didClickEditAccounts(sender: NSTableRowView) { actions.append("edit") }
    func didClickEditName(sender: NSTableRowView) { actions.append("rename") }
    func didClickShowSecretWords(sender: NSTableRowView) { actions.append("export") }
    func didClickRemoveWallet(sender: NSTableRowView) { actions.append("remove") }
}

@MainActor
private final class WalletOperationRecoveryHost {
    enum Operation: CaseIterable { case export, delete }

    let access: WalletAccessTestFixture
    let reader = KeychainCopyMatchingStub()
    let inventory = HeldWalletInventory()
    let authentication = HeldWalletAuthentication()
    let manager: WalletsManager
    let actions: WalletListFixture
    private var retainedController: AccountsListViewController?
    var controller: AccountsListViewController { retainedController! }
    let window: NSWindow
    private let windowController: WalletWindowController
    private let deletionCount: RecoveryDeletionCount
    private let previousActivationPolicy: NSApplication.ActivationPolicy
    private let walletID = "foreground-authentication"

    init(deleteStatus: OSStatus = errSecSuccess, walletReadStatus: @escaping @Sendable () -> OSStatus = { errSecSuccess },
         afterPasswordRead: @escaping @Sendable () -> Void = {},
         startsEmpty: Bool = false, addStatus: @escaping @Sendable () -> OSStatus = { errSecSuccess },
         newWalletReadStatus: (@Sendable (Int, KeychainCopyMatchingStub, String) -> OSStatus)? = nil) async throws {
        let access = WalletAccessTestFixture(password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, as: UTF8.self))
        self.access = access
        try access.unlock()
        reader.attributes = startsEmpty ? [] : [reader.walletAttributes(id: walletID)]
        reader.walletData = startsEmpty ? [:] : [walletID: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let reader = reader
        let inventory = inventory
        let deletionCount = RecoveryDeletionCount()
        self.deletionCount = deletionCount
        let walletID = walletID
        let newWalletReads = Mutex(0)
        let keychain = Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true {
                inventory.waitIfHeld()
            } else if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.\(walletID)" {
                let status = walletReadStatus()
                if status != errSecSuccess { return status }
            } else if let newWalletReadStatus,
                      let account = (query as NSDictionary)[kSecAttrAccount as String] as? String,
                      account.hasPrefix("org.lil.wallet.wallet.") {
                let id = String(account.dropFirst("org.lil.wallet.wallet.".count))
                if reader.walletData[id] != nil {
                    let read = newWalletReads.withLock { $0 += 1; return $0 }
                    let status = newWalletReadStatus(read, reader, id)
                    if status != errSecSuccess { return status }
                }
            }
            let status = reader.copyMatching(query, result)
            if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.password" {
                afterPasswordRead()
            }
            return status
        }, add: { query, _ in
            let status = addStatus()
            guard status == errSecSuccess else { return status }
            let values = query as NSDictionary
            let prefix = "org.lil.wallet.wallet."
            guard let account = values[kSecAttrAccount as String] as? String, account.hasPrefix(prefix),
                  let data = values[kSecValueData as String] as? Data else { return errSecParam }
            let id = String(account.dropFirst(prefix.count))
            guard reader.walletData[id] == nil else { return errSecDuplicateItem }
            reader.walletData[id] = data
            reader.attributes.append(reader.walletAttributes(id: id))
            return errSecSuccess
        }, delete: { query in
            guard (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.\(walletID)" else {
                return errSecParam
            }
            guard deleteStatus == errSecSuccess else { return deleteStatus }
            deletionCount.increment()
            reader.attributes = []
            reader.walletData = [:]
            return errSecSuccess
        })
        manager = WalletsManager(keychain: keychain, walletSourceMutator: RecoveryWalletSourceMutator(),
            notifications: .init(
                postLocalChange: { NotificationCenter.default.post(name: .walletsChanged, object: nil) },
                postMutation: { NotificationCenter.default.post(name: .walletsChanged, object: nil) },
                startObserving: { _, _ in }, stopObserving: { _ in }, isExternalChange: { _ in false }
            ), authorityID: access.authorityID)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windowController = WalletWindowController(window: window)
        previousActivationPolicy = NSApp.activationPolicy()
        let actions = WalletListFixture { [authentication] _, _, challenge in await authentication.run(challenge) }
        self.actions = actions
        retainedController = AccountsListViewController(access: NativeWalletAccess(access.access),
            services: .testing(wallets: manager, fixture: actions),
            openExplorer: { actions.openExplorer($0) }, authenticate: { await actions.authenticate($0, $1, $2) })
        await assertWalletReload(manager)
        windowController.bindAccess(access.access, unlock: {})
        window.contentViewController = controller
        do { try await activate() }
        catch { close(); throw error }
    }

    func setStoredPassword(_ data: Data?) {
        reader.passwordData = data
        access.keychain.passwordData = data
    }

    func begin(_ operation: Operation, waitingFor entered: XCTestExpectation? = nil) async throws {
        switch operation {
        case .export:
            let showKey = NSSelectorFromString("didClickShowKey:")
            let item = try XCTUnwrap(controller.menuForRow(1)?.items.first { $0.action == showKey })
            confirmWarning { _ = controller.perform(showKey, with: item) }
        case .delete:
            let header = try XCTUnwrap(controller.tableView.rowView(atRow: 0, makeIfNecessary: true))
            confirmWarning { controller.didClickRemoveWallet(sender: header) }
        }
        let result = await XCTWaiter.fulfillment(of: [entered ?? authentication.entered], timeout: 3)
        XCTAssertEqual(result, .completed)
    }

    func confirmWarning(_ perform: () -> Void) {
        let acceptWarning = Timer(timeInterval: 0.05, repeats: false) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let warning = NSApp.modalWindow else {
                    XCTFail("Expected the wallet warning modal")
                    NSApp.abortModal()
                    return
                }
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
                warning.orderOut(nil)
                window?.makeKeyAndOrderFront(nil)
            }
        }
        RunLoop.main.add(acceptWarning, forMode: .modalPanel)
        defer { acceptWarning.invalidate() }
        perform()
    }

    func didPerform(_ operation: Operation) -> Bool {
        switch operation {
        case .delete: return deletionCount.value > 0
        case .export:
            return sheetContains(WalletCoreProxyTestVectors.walletCoreJSONMnemonic)
        }
    }

    func releaseController() {
        window.contentViewController = nil
        retainedController = nil
    }

    func sheetContains(_ text: String) -> Bool {
        func contains(_ view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == text || view.subviews.contains(where: contains)
        }
        return window.attachedSheet?.contentView.map(contains) == true
    }

    func close() {
        inventory.release()
        authentication.complete()
        Window.dismissSheets(in: window)
        windowController.close()
        _ = NSApp.setActivationPolicy(previousActivationPolicy)
    }

    private func activate() async throws {
        guard NSApp.activationPolicy() == .regular || NSApp.setActivationPolicy(.regular) else {
            throw RecoveryFocusFailure.unavailable
        }
        window.center()
        NSApp.unhide(nil)
        if !NSApp.isActive {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            configuration.allowsRunningApplicationSubstitution = false
            configuration.addsToRecentItems = false
            configuration.promptsUserIfNeeded = false
            let activatedPID: Int32 = try await withCheckedThrowingContinuation { continuation in
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { application, error in
                    if let application { continuation.resume(returning: application.processIdentifier) }
                    else { continuation.resume(throwing: error ?? RecoveryFocusFailure.unavailable) }
                }
            }
            guard activatedPID == ProcessInfo.processInfo.processIdentifier else {
                throw RecoveryFocusFailure.unavailable
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            Window.activateWindow(window)
            if NSApp.isActive, window.isKeyWindow, NSApp.keyWindow === window { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RecoveryFocusFailure.unavailable
    }
}

private enum RecoveryFocusFailure: Error { case unavailable }

private final class HeldWalletInventory: Sendable {
    let entered = XCTestExpectation(description: "foreground inventory read held")
    private let armed = Mutex(false)
    private let gate = DispatchSemaphore(value: 0)

    func holdNextRead() { armed.withLock { $0 = true } }
    func release() { gate.signal() }

    func waitIfHeld() {
        guard armed.withLock({ value in defer { value = false }; return value }) else { return }
        entered.fulfill()
        XCTAssertEqual(gate.wait(timeout: .now() + 10), .success)
    }
}

private final class HeldWalletAuthentication: Sendable {
    let entered = XCTestExpectation(description: "wallet authentication pending")
    let returned = XCTestExpectation(description: "wallet authentication returned")
    let cancelled = XCTestExpectation(description: "wallet authentication cancelled")
    private let gate = TestGate<Void>()
    private let cancellationCount = Mutex(0)

    var cancellations: Int { cancellationCount.withLock { $0 } }

    func complete() { gate.resolve(()) }

    func run(_ challenge: WalletAuthenticationChallenge) async -> WalletAuthenticationGrant? {
        await withTaskCancellationHandler {
            entered.fulfill()
            await gate.wait()
            let grant = Task.isCancelled ? nil : challenge.issueGrant(for: challenge.authorityID,
                credentialIdentity: .init(status: { .current }))
            returned.fulfill()
            return grant
        } onCancel: {
            challenge.invalidate()
            cancellationCount.withLock { $0 += 1 }
            cancelled.fulfill()
        }
    }
}

private struct RecoveryWalletSourceMutator: WalletSourceMutating {
    func perform<Payload, Result>(preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void, commit: (Payload) throws -> Result) throws -> Result {
        let prepared = try preparing()
        try beforeCommit()
        return try commit(prepared.payload)
    }
}

private final class RecoveryDeletionCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
}

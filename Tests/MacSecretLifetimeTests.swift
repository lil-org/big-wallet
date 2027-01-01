import AppKit
import Security
import Synchronization
import XCTest
import WalletDomain
@testable import WalletAuthority
@testable import Big_Wallet

@MainActor
final class MacSecretLifetimeTests: XCTestCase {
    private static func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { editableField(in: $0) }.first
    }

    func testNameConfirmationSavesInModalAndSheetEditors() async throws {
        for usesSheet in [false, true] {
            let host = try await NameSaveHost()
            var finishSave: CheckedContinuation<Void, Never>?
            defer { finishSave?.resume(); host.close() }
            if !usesSheet { host.windowController.approvalPeer = nil }
            let saveStarted = expectation(description: "Confirmed name save started")
            let saved = expectation(description: "Confirmed name saved")
            var savedNames = [String]()
            var didConfirm = false
            let confirm = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard !didConfirm, let prompt = usesSheet ? host.window.attachedSheet : NSApp.modalWindow else { return }
                    didConfirm = true
                    guard let field = prompt.contentView.flatMap({ Self.editableField(in: $0) }) else {
                        XCTFail("Expected a name editor")
                        if usesSheet { host.window.endSheet(prompt, returnCode: .alertSecondButtonReturn) }
                        else { NSApp.abortModal() }
                        return
                    }
                    XCTAssertEqual(field.stringValue, "Previous name")
                    field.stringValue = "Updated name"
                    if usesSheet {
                        host.window.endSheet(prompt, returnCode: .alertFirstButtonReturn)
                    } else {
                        NSApp.stopModal(withCode: .alertFirstButtonReturn)
                        prompt.orderOut(nil)
                        host.window.makeKeyAndOrderFront(nil)
                    }
                }
            }
            RunLoop.main.add(confirm, forMode: .common)
            RunLoop.main.add(confirm, forMode: .modalPanel)
            defer { confirm.invalidate() }

            host.controller.presentNameEditor(for: host.wallet, initialName: "Previous name", placeholder: Strings.multicoinWallet) { name in
                host.controller.saveName(for: host.wallet) { _ in
                    await withCheckedContinuation { continuation in
                        finishSave = continuation
                        saveStarted.fulfill()
                    }
                    try Task.checkCancellation()
                    savedNames.append(name)
                    saved.fulfill()
                }
            }

            await fulfillment(of: [saveStarted], timeout: 4)
            XCTAssertTrue(host.controller.addButton.isEnabled)
            XCTAssertTrue(host.controller.tableView.isEnabled)
            XCTAssertTrue(host.window.contentViewController === host.controller)
            finishSave?.resume()
            finishSave = nil
            await fulfillment(of: [saved], timeout: 3)
            XCTAssertEqual(savedNames, ["Updated name"])
            await expectEventually { host.controller.addButton.isEnabled && host.controller.tableView.isEnabled }
        }
    }

    func testConfirmedNameSaveOnlyBlocksDuplicateRenamesAndStillCancelsOnLock() async throws {
        for lockDuringSave in [false, true] {
            let host = try await NameSaveHost()
            var finishSave: CheckedContinuation<Void, Never>?
            defer { finishSave?.resume(); host.close() }
            let entered = expectation(description: "Name save is pending")
            let finished = expectation(description: "Name save finished")
            var saved = false
            host.controller.saveName(for: host.wallet) { _ in
                defer { finished.fulfill() }
                await withCheckedContinuation { continuation in
                    finishSave = continuation
                    entered.fulfill()
                }
                try Task.checkCancellation()
                saved = true
            }
            await fulfillment(of: [entered], timeout: 3)
            XCTAssertTrue(host.controller.addButton.isEnabled)
            XCTAssertTrue(host.controller.tableView.isEnabled)
            let header = try XCTUnwrap(host.controller.tableView.rowView(atRow: 0, makeIfNecessary: true) as? AccountsHeaderRowView)
            XCTAssertTrue(header.titleButton.isEnabled)
            let menu = try XCTUnwrap(host.controller.menuForRow(1))
            let rename = NSSelectorFromString("didClickEditAccountName:")
            let copy = NSSelectorFromString("didClickCopyAddress:")
            XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.action == rename }).isEnabled)
            XCTAssertTrue(try XCTUnwrap(menu.items.first { $0.action == copy }).isEnabled)

            host.controller.saveName(for: host.wallet) { _ in XCTFail("Started a second name save while one was pending") }
            XCTAssertTrue(host.window.contentViewController === host.controller)
            if lockDuringSave { host.fixture.access.lock(reason: .systemSleep) }
            finishSave?.resume()
            finishSave = nil
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(saved, !lockDuringSave)
            if lockDuringSave {
                XCTAssertTrue(host.window.contentViewController is WalletLockedViewController)
            } else {
                await expectEventually { host.controller.addButton.isEnabled && host.controller.tableView.isEnabled }
                _ = host.controller.perform(NSSelectorFromString("didClickImportAccount"))
                XCTAssertTrue(host.window.contentViewController is ImportViewController)
            }
        }
    }

    func testNameSaveExplainsPendingLegacyMigration() async throws {
        let host = try await NameSaveHost()
        defer { host.close() }
        host.controller.saveName(for: host.wallet) { _ in throw WalletsMetadataService.LegacyNameMigrationRequired() }
        func containsGuidance(_ view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == Strings.nameMigrationRequired || view.subviews.contains(where: containsGuidance)
        }
        await expectEventually { host.window.attachedSheet?.contentView.map(containsGuidance) == true }
        XCTAssertTrue(host.controller.addButton.isEnabled)
        XCTAssertTrue(host.controller.tableView.isEnabled)
    }

    func testPendingNameSaveSurvivesNavigationUntilTheWindowClosesOrLocks() async throws {
        for end in [End.removal, .windowClose, .lock] {
            let host = try await NameSaveHost()
            let gate = TestGate<Void>()
            defer { gate.resolve(()); host.close() }
            let entered = expectation(description: "Name save started")
            let finished = expectation(description: "Name save finished")
            var saved = false
            host.controller.saveName(for: host.wallet) { _ in
                defer { finished.fulfill() }
                entered.fulfill()
                await gate.wait()
                try Task.checkCancellation()
                saved = true
            }
            await fulfillment(of: [entered], timeout: 3)
            _ = host.controller.perform(NSSelectorFromString("didClickImportAccount"))
            XCTAssertTrue(host.window.contentViewController is ImportViewController)
            switch end {
            case .removal:
                let replacement = AccountsListViewController(access: NativeWalletAccess(host.fixture.access))
                replacement.walletsManager = host.controller.walletsManager
                host.windowController.installProtectedContent(replacement, access: replacement.walletAccess)
                replacement.saveName(for: host.wallet) { _ in XCTFail("Started a duplicate rename after returning") }
            case .windowClose: host.window.close()
            case .lock: host.fixture.access.lock(reason: .systemSleep)
            }
            gate.resolve(())
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(saved, end == .removal)
            XCTAssertTrue(host.windowController.walletEdits.isEmpty)
            XCTAssertNil(host.window.attachedSheet)
        }
    }

    func testRenameFailureAfterNavigationAppearsOnCurrentScreen() async throws {
        let host = try await NameSaveHost()
        let gate = TestGate<Void>()
        defer { gate.resolve(()); host.close() }
        host.controller.saveName(for: host.wallet) { _ in
            await gate.wait()
            throw CocoaError(.fileWriteUnknown)
        }
        _ = host.controller.perform(NSSelectorFromString("didClickImportAccount"))
        let current = try XCTUnwrap(host.window.contentViewController as? ImportViewController)
        gate.resolve(())
        func containsFailure(_ view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == Strings.failedToSaveName || view.subviews.contains(where: containsFailure)
        }
        await expectEventually { host.window.attachedSheet?.contentView.map(containsFailure) == true }
        XCTAssertTrue(host.window.contentViewController === current)
        Window.dismissSheets(in: host.window)
    }

    func testAccountRemovalSurvivesNavigationButCancelsOnLockAndReleasesItsController() async throws {
        enum LockTiming { case during, after, never }
        for (opensEditor, retainsController, lock) in [
            (false, true, LockTiming.after), (true, true, .after), (false, false, .after),
            (false, true, .during), (true, true, .during),
            (false, false, .never), (true, false, .never),
        ] {
            let fixture = WalletAccessTestFixture(password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, as: UTF8.self))
            try fixture.unlock()
            let entered = expectation(description: "account mutation reached commit boundary")
            let exited = expectation(description: "account mutation returned")
            let mutation = HeldAccountMutation(entered: entered, exited: exited)
            defer { mutation.release() }
            let reader = KeychainCopyMatchingStub()
            let key = try XCTUnwrap(WalletStoredKey.importJSON(json: WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture))
            key.addAccountDerivation(address: WalletCoreProxyTestVectors.abandonEthereumSecondAddress,
                coin: .ethereum, derivation: .custom, derivationPath: "m/44'/60'/0'/0/1",
                publicKey: WalletCoreProxyTestVectors.abandonEthereumSecondPublicKey,
                extendedPublicKey: WalletCoreProxyTestVectors.abandonEthereumExtendedPublicKey)
            let original = try XCTUnwrap(key.exportJSON())
            reader.attributes = [reader.walletAttributes(id: "retired-accounts")]
            reader.walletData = ["retired-accounts": original]
            reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
            let writes = Mutex(0)
            var publications = 0
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching, update: { _, attributes in
                writes.withLock { $0 += 1 }
                reader.walletData["retired-accounts"] = (attributes as NSDictionary)[kSecValueData as String] as? Data
                return errSecSuccess
            }), walletSourceMutator: mutation, notifications: .init(
                postLocalChange: {}, postMutation: { publications += 1 },
                startObserving: { _, _ in }, stopObserving: { _ in }, isExternalChange: { _ in false }
            ), authorityID: fixture.authorityID)
            await assertWalletReload(manager)
            XCTAssertEqual(manager.wallets.first?.accounts.count, 2)
            var controller: AccountsListViewController? = AccountsListViewController(access: NativeWalletAccess(fixture.access))
            controller?.walletsManager = manager
            weak let retiredController = controller
            let window = SecretLifetimeWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 400),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let windowController = WalletWindowController(window: window)
            windowController.bindAccess(fixture.access, unlock: {})
            window.contentViewController = controller
            window.orderFront(nil)
            defer { windowController.close() }
            let remove = NSSelectorFromString("didClickRemoveAccount:")
            let item = try XCTUnwrap(controller?.menuForRow(1)?.items.first { $0.action == remove })
            _ = controller?.perform(remove, with: item)
            await fulfillment(of: [entered], timeout: 3)
            if lock == .during {
                fixture.access.isProtectedDataAvailable = { [weak window] in
                    !(window?.contentViewController is ImportViewController || window?.contentViewController is EditAccountsViewController)
                }
            }

            if opensEditor {
                let header = try XCTUnwrap(controller?.tableView.rowView(atRow: 0, makeIfNecessary: true))
                controller?.didClickEditAccounts(sender: header)
                if lock != .during { XCTAssertTrue(window.contentViewController is EditAccountsViewController) }
            } else {
                _ = controller?.perform(NSSelectorFromString("didClickImportAccount"))
                if lock != .during { XCTAssertTrue(window.contentViewController is ImportViewController) }
            }
            XCTAssertEqual(controller?.tableView.numberOfRows, 0)
            if lock == .never {
                controller = nil
                await expectEventually { retiredController == nil }
                mutation.release()
                await fulfillment(of: [exited], timeout: 3)
                await expectEventually { windowController.walletEdits.isEmpty }
                XCTAssertFalse(mutation.wasCancelled)
                XCTAssertEqual(writes.withLock { $0 }, 1)
                XCTAssertEqual(publications, 1)
                XCTAssertNotEqual(reader.walletData["retired-accounts"], original)
                XCTAssertEqual(manager.wallets.first?.accounts.count, 1)
                XCTAssertNil(window.attachedSheet)
                continue
            }
            if lock == .during { XCTAssertTrue(fixture.access.isLocked) }
            else { fixture.access.lock(reason: .systemSleep) }
            let locked = try XCTUnwrap(window.contentViewController as? WalletLockedViewController)
            _ = controller?.perform(NSSelectorFromString("didClickImportAccount"))
            XCTAssertTrue(window.contentViewController === locked)
            if !retainsController {
                controller = nil
                await expectEventually { retiredController == nil }
            }

            mutation.release()
            await fulfillment(of: [exited], timeout: 3)
            await assertWalletReload(manager)
            if retainsController { XCTAssertNotNil(controller) }
            XCTAssertTrue(mutation.wasCancelled)
            XCTAssertEqual(writes.withLock { $0 }, 0)
            XCTAssertEqual(publications, 0)
            XCTAssertEqual(reader.walletData["retired-accounts"], original)
            XCTAssertEqual(manager.wallets.first?.accounts.count, 2)
            XCTAssertTrue(window.contentViewController === locked)
            XCTAssertNil(window.attachedSheet)
        }
    }

    func testImportRevalidatesChangedCredentialsBeforeMutatingTheWallet() async throws {
        let host = try ImportHost()
        defer { host.close() }
        var imports = 0
        host.controller.dependencies.importWallet = { _, _, _ in imports += 1; return Self.wallet }
        let reads = host.fixture.keychain.passwordReadCount
        host.fixture.keychain.passwordData = Data("replacement".utf8)

        let editor = try enter("disposable import draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }

        XCTAssertFalse(host.fixture.access.isLocked)
        XCTAssertEqual(host.fixture.keychain.passwordReadCount, reads)
        host.controller.submit()
        await expectEventually { host.fixture.access.isLocked }

        XCTAssertEqual(imports, 0)
        XCTAssertEqual(host.fixture.keychain.passwordReadCount, reads + 1)
        XCTAssertTrue(host.window.contentViewController is WalletLockedViewController)
        XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
        XCTAssertTrue(editor.string.isEmpty)
    }

    func testSuccessfulImportClearsTheDraftBeforeReplacingContent() async throws {
        let host = try ImportHost()
        defer { host.close() }
        let started = expectation(description: "import started")
        let result = TestGate<Result<WalletSnapshot, Error>>()
        defer { result.resolve(.failure(CancellationError())) }
        host.controller.dependencies.importWallet = { input, password, _ in
            XCTAssertEqual(input, "disposable import draft")
            XCTAssertNil(password)
            started.fulfill()
            return try await result.wait().get()
        }
        let editor = try enter("disposable import draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }
        var clearedBeforeNavigation = false
        host.window.beforeContentReplacement = { next in
            guard next is AccountsListViewController else { return }
            clearedBeforeNavigation = host.controller.textField.stringValue.isEmpty && editor.string.isEmpty &&
                !host.controller.textField.isEnabled && !host.controller.importState.canSubmit
        }

        host.controller.submit()
        await fulfillment(of: [started], timeout: 2)
        result.resolve(.success(Self.wallet))
        await expectEventually { host.window.contentViewController is AccountsListViewController }

        XCTAssertTrue(clearedBeforeNavigation)
        XCTAssertNil(host.controller.textField.currentEditor())
        XCTAssertFalse(editor.allowsUndo)
        let current = host.window.contentViewController
        host.controller.textField.stringValue = "retained callback input"
        host.controller.submit()
        host.controller.cancel()
        XCTAssertTrue(host.window.contentViewController === current)
    }

    func testStoreRecoveryRetryPreservesTheDraftUntilImportSucceeds() async throws {
        let host = try ImportHost()
        defer { host.close() }
        host.windowController.approvalPeer = PeerMeta(title: "fixture")
        let reader = KeychainCopyMatchingStub()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        _ = try enter("recoverable import draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }
        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        var preparations = 0
        var imports = 0
        host.controller.dependencies.prepareStore = {
            preparations += 1
            if manager.isStoreReady { return true }
            return await manager.reloadFromStore()
        }
        host.controller.dependencies.importWallet = { input, password, _ in
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertEqual(input, "recoverable import draft")
            XCTAssertNil(password)
            imports += 1
            return Self.wallet
        }

        host.controller.submit()
        await expectEventually { host.window.attachedSheet != nil }

        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(imports, 0)
        XCTAssertEqual(host.controller.textField.stringValue, "recoverable import draft")
        XCTAssertTrue(host.controller.textField.isEnabled)
        XCTAssertTrue(host.controller.importState.phase.allowsCancellation)
        XCTAssertTrue(host.controller.importState.canSubmit)
        XCTAssertEqual(host.controller.importState.submitTitle, Strings.tryAgain)
        Window.dismissSheets(in: host.window)
        reader.attributesStatus = errSecSuccess

        host.controller.submit()
        await expectEventually { host.window.contentViewController is AccountsListViewController }

        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(imports, 1)
        XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
    }

    func testCancelAndLockDuringStoreRecoveryPreventLateImport() async throws {
        for locks in [false, true] {
            let host = try ImportHost()
            defer { host.close() }
            let entered = expectation(description: "store recovery entered")
            let returned = expectation(description: "store recovery returned")
            let recovery = TestGate<Bool>()
            defer { recovery.resolve(false) }
            host.controller.dependencies.prepareStore = {
                entered.fulfill()
                let result = await recovery.wait()
                returned.fulfill()
                return result
            }
            var imports = 0
            host.controller.dependencies.importWallet = { _, _, _ in imports += 1; return Self.wallet }
            let editor = try enter("cancelled recovery draft", in: host.controller.textField)
            await expectEventually { host.controller.importState.canSubmit }
            host.controller.submit()
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(host.controller.importState.phase.allowsCancellation)
            XCTAssertFalse(host.controller.importState.canSubmit)
            XCTAssertFalse(host.controller.textField.isEnabled)

            if locks { host.fixture.access.lock(reason: .systemSleep) }
            else { host.controller.cancel() }
            let replacement = host.window.contentViewController
            recovery.resolve(true)
            await fulfillment(of: [returned], timeout: 2)
            await Task.yield()

            XCTAssertEqual(imports, 0)
            XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
            XCTAssertTrue(editor.string.isEmpty)
            XCTAssertFalse(host.controller.importState.canSubmit)
            XCTAssertTrue(host.window.contentViewController === replacement)
            XCTAssertNil(host.window.attachedSheet)
        }
    }

    func testMultilinePastePreservesImportWindowSize() async throws {
        let host = try ImportHost()
        defer { host.close() }
        let size = NSSize(width: 250, height: 350)
        host.window.setContentSize(size)
        let controller = host.controller
        let json = try JSONSerialization.data(withJSONObject: ["payload": Array(repeating: "sample", count: 32)], options: .prettyPrinted)
        _ = try enter(String(decoding: json, as: UTF8.self), in: controller.textField)
        await expectEventually { controller.importState.canSubmit }
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.textField.frame.height, 150)
        XCTAssertEqual(controller.view.bounds.size, size)
    }

    func testOversizedImportExplainsTheLimitUntilTheInputIsCorrected() async throws {
        let host = try ImportHost()
        defer { host.close() }
        host.controller.dependencies.validate = { $0 == "oversized" ? .inputTooLarge : .valid }
        _ = try enter("oversized", in: host.controller.textField)
        await expectEventually { host.controller.importState.inputError == Strings.importInputTooLarge }
        XCTAssertFalse(host.controller.importState.canSubmit)
        _ = try enter("valid draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }
        XCTAssertNil(host.controller.importState.inputError)
    }

    func testCancelClearsTheDraftAndRejectsLateValidationInTheSameAccessSession() async throws {
        let host = try ImportHost()
        defer { host.close() }
        let entered = expectation(description: "validation entered")
        let returned = expectation(description: "validation returned")
        let validation = TestGate<WalletsManager.InputValidationResult>()
        defer { validation.resolve(.invalid) }
        host.controller.dependencies.validate = { _ in
            entered.fulfill()
            let result = await validation.wait()
            returned.fulfill()
            return result
        }
        var imports = 0
        host.controller.dependencies.importWallet = { _, _, _ in imports += 1; return Self.wallet }
        let editor = try enter("cancelled draft", in: host.controller.textField)
        await fulfillment(of: [entered], timeout: 2)
        let generation = host.fixture.access.generation

        host.controller.cancel()
        let replacement = host.window.contentViewController
        validation.resolve(.valid)
        await fulfillment(of: [returned], timeout: 2)
        await Task.yield()

        XCTAssertTrue(replacement is AccountsListViewController)
        XCTAssertEqual(host.fixture.access.generation, generation)
        XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertFalse(host.controller.importState.canSubmit)
        host.controller.submit()
        XCTAssertEqual(imports, 0)
        XCTAssertTrue(host.window.contentViewController === replacement)
    }

    func testWindowClearsTheActiveImportEditorBeforeDetachingContent() throws {
        for end in [End.removal, .windowClose, .lock] {
            let host = try ImportHost()
            defer { host.close() }
            try assertFieldClearedBeforeRemoval(host.controller.textField, in: host.window) {
                switch end {
                case .removal: host.controller.cancel()
                case .windowClose: host.window.close()
                case .lock: host.fixture.access.lock(reason: .idle)
                }
            }
            XCTAssertEqual(host.controller.importState.phase, .retired)
        }
    }

    func testWindowClearsTheActivePasswordEditorBeforeDetachingContent() throws {
        let host = try ImportHost()
        defer { host.close() }
        let password = PasswordViewController(configuration: .init(mode: .enter), beginAction: { true }) { _ in
            XCTFail("Replacing the password form must not submit or cancel it")
        }
        host.windowController.installContent(password, while: { true })
        let next = NSViewController()
        next.view = NSView(frame: password.view.frame)
        try assertFieldClearedBeforeRemoval(password.passwordTextField, in: host.window) {
            host.windowController.installContent(next, while: { true })
        }
        XCTAssertTrue(host.window.contentViewController === next)
    }

    private func assertFieldClearedBeforeRemoval(_ field: NSTextField, in window: SecretLifetimeWindow,
                                                 remove: () -> Void) throws {
        let current = try XCTUnwrap(window.contentViewController)
        let editor = try enter("unfinished draft", in: field)
        var detached = false
        window.beforeContentReplacement = { _ in
            guard window.contentViewController === current else { return }
            detached = true
            XCTAssertNil(field.currentEditor())
            XCTAssertTrue(editor.string.isEmpty)
            XCTAssertTrue(field.stringValue.isEmpty)
            XCTAssertFalse(field.isEnabled)
        }
        defer { window.beforeContentReplacement = nil }
        remove()
        XCTAssertTrue(detached)
    }

    func testRemovalCloseAndLockRetireAnImportBeforeItsLateSuccess() async throws {
        for end in [End.removal, .windowClose, .lock] {
            let host = try ImportHost()
            defer { host.close() }
            let started = expectation(description: "held import started")
            let returned = expectation(description: "held import returned")
            let cancelled = expectation(description: "held import cancelled")
            let result = TestGate<Result<WalletSnapshot, Error>>()
            defer { result.resolve(.failure(CancellationError())) }
            host.controller.dependencies.importWallet = { _, _, _ in
                try await withTaskCancellationHandler {
                    started.fulfill()
                    let value = await result.wait()
                    returned.fulfill()
                    return try value.get()
                } onCancel: {
                    cancelled.fulfill()
                }
            }
            let editor = try enter("in-flight draft", in: host.controller.textField)
            await expectEventually { host.controller.importState.canSubmit }
            host.controller.submit()
            await fulfillment(of: [started], timeout: 2)
            let replacement = NSViewController()
            replacement.view = NSView(frame: host.controller.view.frame)
            switch end {
            case .removal:
                host.windowController.installContent(replacement, while: { true })
                XCTAssertTrue(host.windowController.contentViewController === replacement)
            case .windowClose: host.window.close()
            case .lock: host.fixture.access.lock(reason: .idle)
            }
            await expectEventually { host.controller.textField.stringValue.isEmpty }
            await fulfillment(of: [cancelled], timeout: 2)
            let current = host.window.contentViewController
            result.resolve(.success(Self.wallet))
            await fulfillment(of: [returned], timeout: 2)
            await Task.yield()

            XCTAssertTrue(editor.string.isEmpty)
            XCTAssertFalse(host.controller.textField.isEnabled)
            XCTAssertFalse(host.controller.importState.canSubmit)
            XCTAssertTrue(host.window.contentViewController === current)
            if end == .windowClose { XCTAssertFalse(host.window.isVisible) }
        }
    }

    func testRecoverableFailureKeepsTheDraftButClearsTheKeystorePasswordBeforeImport() async throws {
        let host = try ImportHost()
        defer { host.close() }
        host.windowController.approvalPeer = PeerMeta(title: "fixture")
        host.controller.dependencies.validate = { _ in .requiresPassword }
        var passwordField: NSSecureTextField?
        var passwordEditor: NSTextView?
        host.controller.dependencies.runPasswordPrompt = { alert in
            let field = alert.accessoryView as! NSSecureTextField
            passwordField = field
            alert.layout()
            XCTAssertTrue(field.window === alert.window)
            alert.window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            alert.window.orderFront(nil)
            XCTAssertTrue(alert.window.makeFirstResponder(field))
            defer { alert.window.orderOut(nil) }
            passwordEditor = try? self.enter("keystore-password", in: field)
            return .alertFirstButtonReturn
        }
        let imported = expectation(description: "password cleared before import")
        host.controller.dependencies.importWallet = { input, password, _ in
            XCTAssertEqual(input, "encrypted wallet draft")
            XCTAssertEqual(password, "keystore-password")
            XCTAssertEqual(passwordField?.stringValue, "")
            XCTAssertEqual(passwordEditor?.string, "")
            imported.fulfill()
            throw ImportFailure.expected
        }
        _ = try enter("encrypted wallet draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }

        host.controller.submit()
        await fulfillment(of: [imported], timeout: 2)
        await expectEventually { host.window.attachedSheet != nil }

        XCTAssertTrue(host.window.contentViewController === host.controller)
        XCTAssertEqual(host.controller.textField.stringValue, "encrypted wallet draft")
        XCTAssertTrue(host.controller.textField.isEnabled)
        XCTAssertTrue(host.controller.importState.canSubmit)
        XCTAssertTrue(host.controller.importState.phase.allowsCancellation)
        XCTAssertFalse(try XCTUnwrap(passwordEditor).allowsUndo)
        Window.dismissSheets(in: host.window)
    }

    func testCancellingKeystorePromptClearsOnlyItsPassword() async throws {
        let host = try ImportHost()
        defer { host.close() }
        host.controller.dependencies.validate = { _ in .requiresPassword }
        var passwordField: NSSecureTextField?
        var passwordEditor: NSTextView?
        host.controller.dependencies.runPasswordPrompt = { alert in
            let field = alert.accessoryView as! NSSecureTextField
            passwordField = field
            alert.layout()
            XCTAssertTrue(field.window === alert.window)
            alert.window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            alert.window.orderFront(nil)
            XCTAssertTrue(alert.window.makeFirstResponder(field))
            defer { alert.window.orderOut(nil) }
            passwordEditor = try? self.enter("cancelled password", in: field)
            return .alertSecondButtonReturn
        }
        var imports = 0
        host.controller.dependencies.importWallet = { _, _, _ in imports += 1; return Self.wallet }
        _ = try enter("recoverable draft", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }

        host.controller.submit()

        XCTAssertEqual(passwordField?.stringValue, "")
        XCTAssertEqual(passwordEditor?.string, "")
        XCTAssertFalse(try XCTUnwrap(passwordEditor).allowsUndo)
        XCTAssertEqual(host.controller.textField.stringValue, "recoverable draft")
        XCTAssertTrue(host.controller.textField.isEnabled)
        XCTAssertEqual(imports, 0)
    }

    func testImportSecretEditingDoesNotCreateUndoOrDeleteUnrelatedTextUndo() throws {
        let host = try ImportHost()
        defer { host.close() }
        let unrelated = NSTextView(frame: NSRect(x: 0, y: 0, width: 180, height: 30))
        unrelated.allowsUndo = true
        host.controller.view.addSubview(unrelated)
        XCTAssertTrue(host.window.makeFirstResponder(unrelated))
        unrelated.insertText("unrelated notes", replacementRange: NSRange(location: 0, length: 0))
        unrelated.breakUndoCoalescing()
        let undo = try XCTUnwrap(unrelated.undoManager)
        XCTAssertTrue(undo === host.window.ownedUndoManager)
        XCTAssertTrue(undo.canUndo)
        let editor = try enter("secret that must not be undoable", in: host.controller.textField)
        XCTAssertFalse(editor.allowsUndo)

        host.controller.cancel()

        XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(unrelated.string, "")
        XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
        XCTAssertTrue(editor.string.isEmpty)
    }

    func testLockDuringKeystorePromptClearsBothInputsAndRejectsItsConfirmation() async throws {
        let host = try ImportHost()
        defer { host.close() }
        host.controller.dependencies.validate = { _ in .requiresPassword }
        var imports = 0
        host.controller.dependencies.importWallet = { _, _, _ in imports += 1; return Self.wallet }
        var passwordField: NSSecureTextField?
        var passwordEditor: NSTextView?
        host.controller.dependencies.runPasswordPrompt = { [weak host] alert in
            guard let host else {
                XCTFail("Import host disappeared before its prompt completed")
                return .alertSecondButtonReturn
            }
            let field = alert.accessoryView as! NSSecureTextField
            passwordField = field
            alert.layout()
            XCTAssertTrue(field.window === alert.window)
            alert.window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            alert.window.orderFront(nil)
            XCTAssertTrue(alert.window.makeFirstResponder(field))
            defer { alert.window.orderOut(nil) }
            passwordEditor = try? self.enter("interrupted password", in: field)
            host.fixture.access.lock(reason: .systemSleep)
            XCTAssertTrue(field.stringValue.isEmpty)
            XCTAssertTrue(host.controller.textField.stringValue.isEmpty)
            return .alertFirstButtonReturn
        }
        _ = try enter("interrupted keystore", in: host.controller.textField)
        await expectEventually { host.controller.importState.canSubmit }

        host.controller.submit()

        XCTAssertEqual(passwordField?.stringValue, "")
        XCTAssertEqual(passwordEditor?.string, "")
        XCTAssertEqual(imports, 0)
        XCTAssertTrue(host.window.contentViewController is WalletLockedViewController)
    }

    func testRetiredPasswordClearsItsRealFieldEditorWithoutUndo() throws {
        var submissions = 0
        let controller = PasswordViewController(configuration: .init(mode: .enter), beginAction: { true }) { _ in submissions += 1 }
        let window = SecretLifetimeWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 300, height: 350),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close() }
        let editor = try enter("secret password", in: controller.passwordTextField)
        XCTAssertFalse(editor.allowsUndo)
        XCTAssertFalse(window.ownedUndoManager.canUndo)

        controller.retire()

        XCTAssertTrue(controller.passwordTextField.stringValue.isEmpty)
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertNil(controller.passwordTextField.currentEditor())
        XCTAssertFalse(window.ownedUndoManager.canUndo)
        controller.passwordTextField.stringValue = "retained password"
        controller.submit()
        controller.cancel()
        XCTAssertEqual(submissions, 0)
    }

    private func enter(_ text: String, in field: NSTextField) throws -> NSTextView {
        field.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotNil(field.window)
        XCTAssertTrue(field.isEnabled)
        if field.currentEditor() == nil { field.selectText(nil) }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        field.validateEditing()
        XCTAssertEqual(field.stringValue, text)
        return editor
    }

    private enum End { case removal, windowClose, lock }
    private enum ImportFailure: Error { case expected }
    private static var wallet: WalletSnapshot { .init(id: "imported-fixture", isMnemonic: true, accounts: []) }
}

private final class HeldAccountMutation: WalletSourceMutating {
    private let entered: XCTestExpectation
    private let exited: XCTestExpectation
    private let gate = DispatchSemaphore(value: 0)
    private let cancelled = Mutex(false)

    init(entered: XCTestExpectation, exited: XCTestExpectation) {
        self.entered = entered
        self.exited = exited
    }

    var wasCancelled: Bool { cancelled.withLock { $0 } }

    func release() { gate.signal() }

    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        let prepared = try preparing()
        entered.fulfill()
        defer { exited.fulfill() }
        guard gate.wait(timeout: .now() + 10) == .success else {
            XCTFail("Account mutation was not released")
            throw CancellationError()
        }
        cancelled.withLock { $0 = Task.isCancelled }
        try beforeCommit()
        return try commit(prepared.payload)
    }
}

@MainActor
private final class NameSaveHost {
    let fixture = WalletAccessTestFixture(password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, as: UTF8.self))
    let controller: AccountsListViewController
    let window: SecretLifetimeWindow
    let windowController: WalletWindowController
    let wallet: WalletSnapshot

    init() async throws {
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "name-save")]
        reader.walletData = ["name-save": WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching), authorityID: fixture.authorityID)
        await assertWalletReload(manager)
        wallet = try XCTUnwrap(manager.wallets.first)
        controller = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        controller.walletsManager = manager
        window = SecretLifetimeWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windowController = WalletWindowController(window: window)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        windowController.bindAccess(fixture.access, unlock: {})
        window.contentViewController = controller
        window.orderFront(nil)
    }

    func close() { windowController.close() }
}

@MainActor
private final class ImportHost {
    let fixture = WalletAccessTestFixture()
    let controller: ImportViewController
    let window: SecretLifetimeWindow
    let windowController: WalletWindowController

    init() throws {
        try fixture.unlock()
        controller = ImportViewController(access: NativeWalletAccess(fixture.access))
        controller.dependencies.validate = { _ in .valid }
        controller.dependencies.prepareStore = { true }
        controller.dependencies.importWallet = { _, _, _ in throw CancellationError() }
        window = SecretLifetimeWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 300, height: 350),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windowController = WalletWindowController(window: window)
        windowController.bindAccess(fixture.access, unlock: {})
        window.contentViewController = controller
        window.orderFront(nil)
    }

    func close() {
        window.beforeContentReplacement = nil
        Window.dismissSheets(in: window)
        window.close()
    }
}

@MainActor
private final class SecretLifetimeWindow: NSWindow {
    let ownedUndoManager = UndoManager()
    var beforeContentReplacement: ((NSViewController?) -> Void)?

    override var undoManager: UndoManager? { ownedUndoManager }

    override var contentViewController: NSViewController? {
        willSet { beforeContentReplacement?(newValue) }
    }
}

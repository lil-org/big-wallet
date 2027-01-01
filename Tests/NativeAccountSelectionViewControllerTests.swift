import WalletDomain
@testable import WalletAuthority
import AppKit
import SwiftUI
import Security
import XCTest
@testable import Big_Wallet

@MainActor
final class NativeAccountSelectionViewControllerTests: XCTestCase {
    func testNetworkSheetCanDismissAfterStoreFailureWithoutApplyingASelection() async throws {
        let replacementNetwork = try XCTUnwrap(AuthorityTestNetworks.resolver.network(chainId: 10))
        for proposedNetwork in [nil, replacementNetwork] {
            let reader = KeychainCopyMatchingStub()
            reader.attributes = [reader.walletAttributes(id: "network-sheet")]
            reader.walletData = ["network-sheet": WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture]
            let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
            await assertWalletReload(manager)
            let controller = try accountSelectionController(manager: manager, mode: .selectAccount,
                selectedAccounts: [], coinType: .ethereum)
            let originalNetwork = controller.accountSelection.network
            let window = accountSelectionWindow(controller: controller)
            defer {
                controller.endAllSheets()
                window.close()
            }
            controller.selectNetwork()
            let sheet = try XCTUnwrap(window.attachedSheet)
            reader.attributesStatus = errSecInteractionNotAllowed
            await assertWalletReload(manager, succeeds: false)
            XCTAssertTrue(window.attachedSheet === sheet)
            XCTAssertFalse(controller.presentation.canSelectNetwork)

            controller.completeNetworkSelection(proposedNetwork)

            await expectEventually { window.attachedSheet == nil }
            XCTAssertEqual(controller.accountSelection.network, originalNetwork)
            XCTAssertFalse(controller.accountSelection.hasCompleted)
            XCTAssertTrue(controller.accountSelection.review.isActive)
            XCTAssertTrue(controller.list.status?.canRetry == true)
        }
    }

    func testFailedStoreLoadKeepsApprovalPendingAndAllowsCancellation() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        var decisions = [[SpecificWalletAccount]?]()
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount,
            selectedAccounts: [], completion: { accounts, _ in decisions.append(accounts) })

        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertTrue(controller.presentation.canCancel)
        XCTAssertEqual(controller.presentation.secondaryTitle, Strings.cancel)
        XCTAssertTrue(controller.list.status?.canRetry == true)
        controller.submit()
        XCTAssertTrue(decisions.isEmpty)

        controller.selectionActions.secondaryAction()
        XCTAssertEqual(decisions.count, 1)
        XCTAssertNil(decisions.first!)
    }

    func testCancelCapturedDuringStoreFailureCannotDisconnectAfterRecovery() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        reader.attributes = [reader.walletAttributes(id: "retry-connection")]
        reader.walletData = ["retry-connection": WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture]
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        var decisions = [[SpecificWalletAccount]?]()
        let session = NativeAccountSelectionSession(
            action: .init(coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [.ethereum], network: nil),
            mode: .switchAccount, review: try nativeReviewForTesting()
        ) { accounts, _ in decisions.append(accounts) }
        let controller = NativeAccountSelectionViewController(accountSelection: session,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: manager,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
        _ = controller.view
        XCTAssertEqual(controller.presentation.secondaryTitle, Strings.cancel)
        let cancel = controller.selectionActions.secondaryAction
        controller.disconnect()
        XCTAssertTrue(decisions.isEmpty)

        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)
        XCTAssertEqual(controller.presentation.secondaryTitle, Strings.disconnect)
        cancel()

        XCTAssertEqual(decisions, [nil])
    }

    func testStoreRetryRestoresAccountSelectionWithoutReplacingApproval() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        reader.attributes = [reader.walletAttributes(id: "retry-selection")]
        reader.walletData = ["retry-selection": WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture]
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        let session = controller.accountSelection

        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.tableView.numberOfRows > 0 }

        XCTAssertTrue(controller.accountSelection === session)
        XCTAssertTrue(session.review.isActive)
        XCTAssertFalse(session.hasCompleted)
        XCTAssertTrue(controller.list.status == nil)
    }

    func testCorruptRefreshReplacesCachedAccountsWithRecoveryRowsUntilStoreRecovers() async throws {
        let reader = KeychainCopyMatchingStub()
        let data = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        let ids = ["corrupt-selection", "healthy-selection"]
        reader.attributes = ids.map { reader.walletAttributes(id: $0) }
        reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, data) })
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let wallet = try XCTUnwrap(manager.wallets.first { $0.id == ids[0] })
        let selected = SpecificWalletAccount(walletId: wallet.id, account: try XCTUnwrap(wallet.accounts.first))
        var decisions = [[SpecificWalletAccount]?]()
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount,
            selectedAccounts: [selected], completion: { accounts, _ in decisions.append(accounts) })
        let session = controller.accountSelection
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        XCTAssertEqual(controller.tableView.numberOfRows, 5)
        XCTAssertTrue(controller.presentation.canSubmit)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(controller.tableView.numberOfRows, 4)
        XCTAssertFalse(controller.presentation.canSubmit)
        controller.submit()
        XCTAssertTrue(decisions.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData[ids[0]] = Data()
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
        let recoveryRow = try XCTUnwrap(controller.tableView(
            controller.tableView, rowViewForRow: 1) as? AccountCellView)
        XCTAssertTrue(recoveryRow.labelView.rootView.isDisabled)
        XCTAssertEqual(controller.list.status?.message, Strings.failedToLoad)
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertFalse(controller.tableView(controller.tableView, shouldSelectRow: 1))
        controller.submit()
        XCTAssertTrue(decisions.isEmpty)

        reader.walletData[ids[1]] = Data()
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertTrue(controller.presentation.canCancel)
        XCTAssertTrue(controller.list.status?.canRetry == true)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        controller.submit()
        XCTAssertTrue(decisions.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, data) })
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.tableView.numberOfRows == 5 }
        XCTAssertTrue(controller.accountSelection === session)
        XCTAssertTrue(session.review.isActive)
        XCTAssertFalse(session.hasCompleted)
        XCTAssertEqual(session.selectedAccounts, [selected])
        XCTAssertTrue(controller.presentation.canSubmit)

        session.review.invalidate()
        controller.submit()
        XCTAssertTrue(decisions.isEmpty)
    }

    func testControllersLoadIndependentInstancesOfTheSharedAccountView() async throws {
        let manager = try await accountSelectionWalletsManager()
        let selection = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        let management = try managementController(manager: manager)
        XCTAssertFalse(selection.list === management.list)
        XCTAssertFalse(selection.tableView === management.tableView)
        XCTAssertEqual(selection.view.frame.size, NSSize(width: 250, height: 468))
        XCTAssertEqual(management.view.frame.size, NSSize(width: 250, height: 350))
        selection.view.layoutSubtreeIfNeeded()
        management.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(selection.view.bounds.height - selection.list.scroll.frameInWallet(selection.view).maxY, 60)
        XCTAssertEqual(management.list.scroll.frameInWallet(management.view).maxY, management.view.bounds.height, accuracy: 1)
        XCTAssertTrue(selection.tableView(selection.tableView, rowViewForRow: 1) is AccountCellView)
        XCTAssertTrue(management.tableView(management.tableView, rowViewForRow: 1) is AccountCellView)
    }

    func testApprovalPickerBlocksWalletManagementActions() async throws {
        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            let manager = try await accountSelectionWalletsManager()
            let wallet = try XCTUnwrap(manager.wallets.first)
            let selected = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
            let controller = try accountSelectionController(
                manager: manager, mode: mode, selectedAccounts: [selected]
            )
            let window = accountSelectionWindow(controller: controller)
            let windowController = try XCTUnwrap(window.windowController as? WalletWindowController)
            windowController.approvalPeer = PeerMeta(title: "wallet.example")
            defer { windowController.close() }
            let table = try XCTUnwrap(controller.tableView)
            let header = try XCTUnwrap(table.rowView(atRow: 0, makeIfNecessary: true) as? AccountsHeaderRowView)
            let menu = PopupRecordingMenu()
            header.titleButton.menu = menu
            menu.onPopup = { XCTFail("Approval headers must not open management menus") }
            let originalAccounts = wallet.accounts

            XCTAssertFalse(controller.responds(to: NSSelectorFromString("addButtonTapped:")))
            XCTAssertNil(controller.tableView.menu)
            XCTAssertNil(controller.tableView.menuSource)
            XCTAssertFalse((controller as AnyObject) is any TableViewMenuSource)
            XCTAssertFalse((controller as AnyObject) is any AccountsHeaderDelegate)
            XCTAssertFalse(header.titleButton.isEnabled)
            XCTAssertNil(header.titleButton.image)
            header.showMenu()
            for selector in ["didClickCreateAccount", "didClickImportAccount", "didClickRemoveWallet:",
                             "didClickRemoveAccount:", "didClickEditAccountName:", "didClickShowKey:",
                             "didClickShowSpecificPrivateKey:"] {
                XCTAssertFalse(controller.responds(to: NSSelectorFromString(selector)))
            }
            XCTAssertFalse(controller.responds(to: NSSelectorFromString("didClickEditAccountsWithSender:")))
            XCTAssertFalse(controller.responds(to: NSSelectorFromString("didClickEditNameWithSender:")))
            XCTAssertFalse(controller.responds(to: NSSelectorFromString("didClickShowSecretWordsWithSender:")))
            XCTAssertFalse(controller.responds(to: NSSelectorFromString("didClickRemoveWalletWithSender:")))

            XCTAssertTrue(window.contentViewController === controller)
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [selected])
            XCTAssertFalse(try XCTUnwrap(controller.accountSelection).hasCompleted)
            await assertWalletReload(manager)
            XCTAssertEqual(manager.currentWallet(id: wallet.id)?.accounts, originalAccounts)
        }
    }

    func testManageWalletsCanRetryAfterStoreFailureDuringHandoff() async throws {
        let reader = KeychainCopyMatchingStub()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        var launches = 0
        let entered = expectation(description: "Management handoff started while storage is valid")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        controller.openWalletManagement = {
            launches += 1
            entered.fulfill()
            await release.wait()
            return true
        }

        _ = controller.perform(NSSelectorFromString("manageWallets"))
        let launch = try XCTUnwrap(controller.managementTask)
        await fulfillment(of: [entered], timeout: 2)
        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        release.resolve(())
        await launch.value
        XCTAssertEqual(launches, 1)
        _ = controller.perform(NSSelectorFromString("manageWallets"))
        XCTAssertEqual(launches, 1)

        reader.attributesStatus = errSecSuccess
        await assertWalletReload(manager)
        let manageRow = controller.numberOfRows(in: controller.tableView) - 1
        XCTAssertEqual(controller.tableView(controller.tableView, rowViewForRow: manageRow)?.alphaValue, 1)
        controller.openWalletManagement = { launches += 1; return true }
        _ = controller.perform(NSSelectorFromString("manageWallets"))
        await controller.managementTask?.value
        XCTAssertEqual(launches, 2)
        XCTAssertTrue(controller.accountSelection.review.isActive)
        XCTAssertFalse(controller.accountSelection.hasCompleted)
    }

    func testManageWalletsHandoffKeepsApprovalPendingAndFencesLateCallbacks() async throws {
        let controller = try accountSelectionController(
            manager: try await accountSelectionWalletsManager(), mode: .selectAccount,
            selectedAccounts: []
        )
        let window = accountSelectionWindow(controller: controller)
        let windowController = try XCTUnwrap(window.windowController as? WalletWindowController)
        windowController.approvalPeer = PeerMeta(title: "wallet.example")
        defer { windowController.close() }
        let session = try XCTUnwrap(controller.accountSelection)
        var launches = 0
        let entered = (1...3).map { expectation(description: "management launch \($0) entered") }
        let replies = (1...3).map { _ in TestGate<Bool>() }
        defer { replies.forEach { $0.resolve(false) } }
        controller.openWalletManagement = {
            let index = launches
            launches += 1
            guard replies.indices.contains(index) else {
                XCTFail("Retired management action launched again")
                return false
            }
            entered[index].fulfill()
            return await replies[index].wait()
        }
        let manageRow = controller.numberOfRows(in: controller.tableView) - 1
        try clickAccountRow(manageRow, in: controller.tableView, window: window)
        _ = controller.perform(NSSelectorFromString("manageWallets"))
        await fulfillment(of: [entered[0]], timeout: 2)
        XCTAssertEqual(launches, 1)
        let launch = try XCTUnwrap(controller.managementTask)
        replies[0].resolve(true)
        await launch.value
        let row = try XCTUnwrap(controller.tableView(controller.tableView, rowViewForRow: manageRow) as? HostedTableRow<AccountOptionRow>)
        XCTAssertTrue(row.host.rootView.isEnabled)
        XCTAssertTrue(window.contentViewController === controller)
        XCTAssertTrue(session.review.isActive)
        XCTAssertFalse(session.hasCompleted)
        XCTAssertNil(window.attachedSheet)

        _ = controller.perform(NSSelectorFromString("manageWallets"))
        await fulfillment(of: [entered[1]], timeout: 2)
        XCTAssertEqual(launches, 2)
        replies[1].resolve(false)
        await expectEventually { window.attachedSheet != nil }
        let errorSheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(errorSheet, returnCode: .alertFirstButtonReturn)
        errorSheet.orderOut(nil)
        XCTAssertFalse(session.hasCompleted)

        _ = controller.perform(NSSelectorFromString("manageWallets"))
        await fulfillment(of: [entered[2]], timeout: 2)
        XCTAssertEqual(launches, 3)
        session.review.invalidate()
        replies[2].resolve(false)
        _ = controller.perform(NSSelectorFromString("manageWallets"))
        XCTAssertEqual(launches, 3)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.contentViewController === controller)
        XCTAssertFalse(session.hasCompleted)
    }

    func testEmptyApprovalShowsRequesterAndSeparateWalletManagement() async throws {
        let reader = KeychainCopyMatchingStub()
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            let controller = try accountSelectionController(manager: manager, mode: mode, selectedAccounts: [])
            let window = accountSelectionWindow(controller: controller)
            let windowController = try XCTUnwrap(window.windowController as? WalletWindowController)
            let origin = "https://long-subdomain-with-a-shared-prefix.wallet.example:8443"
            windowController.approvalPeer = PeerMeta(title: origin)
            defer { windowController.close() }
            controller.viewDidAppear()
            var launches = 0
            controller.openWalletManagement = { launches += 1; return true }
            XCTAssertFalse(controller.presentation.origin.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(controller.presentation.origin.stringValue, origin)
            XCTAssertEqual(controller.presentation.origin.toolTip, origin)
            XCTAssertEqual(controller.presentation.origin.lineBreakMode, .byTruncatingMiddle)
            XCTAssertTrue(controller.presentation.origin.isSelectable)
            XCTAssertTrue(controller.presentation.origin.window === window)
            XCTAssertEqual(controller.presentation.title, mode == .selectAccount ? Strings.selectAccount : Strings.switchAccount)
            XCTAssertFalse(controller.presentation.canSubmit)
            XCTAssertFalse(controller.responds(to: NSSelectorFromString("addButtonTapped:")))
            XCTAssertEqual(controller.numberOfRows(in: controller.tableView), 2)
            let guidance = try XCTUnwrap(controller.tableView(controller.tableView, rowViewForRow: 0))
            XCTAssertTrue(guidance is HostedTableRow<AccountManagementGuidance>)
            XCTAssertFalse(controller.tableView(controller.tableView, shouldSelectRow: 0))
            XCTAssertTrue(window.makeFirstResponder(controller.tableView))
            try pressDownArrow(in: controller.tableView, window: window)
            XCTAssertEqual(controller.tableView.selectedRow, 1)
            try pressKey(" ", keyCode: 49, in: controller.tableView, window: window)
            await expectEventually { launches == 1 }
            XCTAssertEqual(launches, 1)
            XCTAssertTrue(window.contentViewController === controller)
            XCTAssertFalse(try XCTUnwrap(controller.accountSelection).hasCompleted)
        }
    }

    func testApprovalPickerRefreshPreservesOnlyExistingSelectionsWithoutSubmitting() async throws {
        typealias Vectors = WalletCoreProxyTestVectors
        let reader = KeychainCopyMatchingStub()
        let walletID = "selection-wallet"
        reader.attributes = [reader.walletAttributes(id: walletID)]
        let key = try XCTUnwrap(WalletStoredKey.importJSON(json: Vectors.walletCoreJSONMnemonicFixture))
        reader.walletData[walletID] = try XCTUnwrap(key.exportJSON())
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let account = try XCTUnwrap(manager.wallets.first?.accounts.first)
        let selected = SpecificWalletAccount(walletId: walletID, account: account)
        var submissions = 0
        let controller = try accountSelectionController(
            manager: manager, mode: .selectAccount, selectedAccounts: [selected],
            completion: { _, _ in submissions += 1 }
        )
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let initialRows = controller.numberOfRows(in: controller.tableView)
        key.addAccountDerivation(
            address: Vectors.abandonEthereumSecondAddress, coin: .ethereum, derivation: .custom,
            derivationPath: "m/44'/60'/0'/0/1", publicKey: Vectors.abandonEthereumSecondPublicKey,
            extendedPublicKey: Vectors.abandonEthereumExtendedPublicKey
        )
        reader.walletData[walletID] = try XCTUnwrap(key.exportJSON())
        await manager.handleExternalWalletStoreChange().value
        XCTAssertEqual(controller.numberOfRows(in: controller.tableView), initialRows + 1)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [selected])
        XCTAssertTrue(controller.presentation.canSubmit)
        XCTAssertEqual(submissions, 0)

        key.removeAccountForCoinDerivationPath(coin: account.coin, derivationPath: account.derivationPath)
        reader.walletData[walletID] = try XCTUnwrap(key.exportJSON())
        await manager.handleExternalWalletStoreChange().value
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertEqual(submissions, 0)
    }

    func testSelectionSubmissionKeepsReviewAliveAndFencesReentrantSubmission() async throws {
        let lifetime = try nativeReviewForTesting()
        var completions = 0
        let session = NativeAccountSelectionSession(
            action: .init(coinType: nil, selectedAccounts: [],
                          initiallyConnectedProviders: [], network: nil),
            mode: .selectAccount, review: lifetime
        ) { _, _ in completions += 1 }

        session.complete(accounts: []) {
            XCTAssertTrue(session.hasCompleted)
            XCTAssertTrue(lifetime.isActive)
            session.complete(accounts: nil)
        }
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(lifetime.isActive)
        lifetime.invalidate()
        session.complete(accounts: nil)
        XCTAssertEqual(completions, 1)
    }

    func testSwitchAccountHeaderDoesNotDependOnConnectedProviders() async throws {
        let action = SelectAccountAction(
            coinType: nil,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: nil
        )
        let session = NativeAccountSelectionSession(
            action: action,
            mode: .switchAccount,
            review: try nativeReviewForTesting(),
            completion: { _, _ in }
        )

        let controller = NativeAccountSelectionViewController(accountSelection: session,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: WalletListServices.testing().wallets,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
        _ = controller.view
        XCTAssertEqual(controller.presentation.title, Strings.switchAccount)
    }

    func testAccountSelectionCompletionUsesSessionNetwork() async throws {
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: AuthorityTestNetworks.resolver.network(chainId: 1)
        )
        let changedNetwork = try XCTUnwrap(AuthorityTestNetworks.resolver.network(chainId: 10))
        var completedNetwork: EthereumNetwork?
        let session = NativeAccountSelectionSession(
            action: action,
            mode: .selectAccount,
            review: try nativeReviewForTesting(),
            completion: { _, network in completedNetwork = network }
        )
        session.network = changedNetwork

        session.complete(accounts: [])

        XCTAssertEqual(completedNetwork, changedNetwork)
    }

    func testMissingEthereumNetworkRequiresExplicitSelectionBeforeApproval() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let ethereum = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let chosen = try XCTUnwrap(AuthorityTestNetworks.resolver.network(chainId: 10))
        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            var decisions = [EthereumNetwork?]()
            let session = NativeAccountSelectionSession(
                action: .init(coinType: mode == .selectAccount ? .ethereum : nil, selectedAccounts: [ethereum],
                              initiallyConnectedProviders: mode == .switchAccount ? [.ethereum] : [], network: nil),
                mode: mode, review: try nativeReviewForTesting()
            ) { accounts, network in
                XCTAssertEqual(accounts, [ethereum])
                decisions.append(network)
            }
            let controller = NativeAccountSelectionViewController(accountSelection: session,
                access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: manager,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
            let owner = Window.showNew(closeOthers: false, activates: false)
            let window = try XCTUnwrap(owner.window)
            defer { owner.close() }
            owner.bindAccess(controller.walletAccess.controller, unlock: {})
            owner.installProtectedContent(controller, access: controller.walletAccess)
            Window.activateWindow(window)
            guard await expectEventually({ window.isKeyWindow }) else { return }
            XCTAssertNil(session.network)
            XCTAssertFalse(session.canSubmitSelection())
            XCTAssertFalse(controller.presentation.showsNetwork)
            XCTAssertTrue(controller.presentation.canSubmit)
            XCTAssertEqual(controller.presentation.primaryTitle, Strings.selectNetwork)
            session.complete(accounts: [ethereum])
            XCTAssertFalse(session.hasCompleted)

            XCTAssertTrue(window.makeFirstResponder(nil))
            try sendKeyToWindow("\r", keyCode: 36, window: window)
            guard await expectEventually({ window.attachedSheet != nil }) else { return }
            XCTAssertFalse(session.hasCompleted)
            XCTAssertTrue(decisions.isEmpty)
            controller.completeNetworkSelection(nil)
            await expectEventually { window.attachedSheet == nil }
            XCTAssertNil(session.network)
            XCTAssertEqual(controller.presentation.primaryTitle, Strings.selectNetwork)

            let chooseNetwork = controller.selectionActions.primaryAction
            chooseNetwork()
            guard await expectEventually({ window.attachedSheet != nil }) else { return }
            controller.completeNetworkSelection(chosen)
            await expectEventually { window.attachedSheet == nil }
            XCTAssertTrue(decisions.isEmpty)
            XCTAssertTrue(session.canSubmitSelection())
            XCTAssertEqual(controller.presentation.primaryTitle, mode == .selectAccount ? Strings.connect : Strings.ok)
            XCTAssertTrue(controller.presentation.showsNetwork)
            XCTAssertEqual(controller.presentation.networkName, ApprovalTextSanitizer.networkLabel(chosen))

            chooseNetwork()
            XCTAssertTrue(decisions.isEmpty)
            XCTAssertFalse(session.hasCompleted)
            XCTAssertNil(window.attachedSheet)
            controller.selectionActions.primaryAction()
            XCTAssertEqual(decisions, [chosen])
        }
    }

    func testMissingEthereumNetworkAllowsSolanaOnlySwitchAndDisconnect() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let ethereum = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let solana = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[2])
        for disconnect in [false, true] {
            var decisions = [[SpecificWalletAccount]?]()
            let session = NativeAccountSelectionSession(
                action: .init(coinType: nil, selectedAccounts: [ethereum, solana],
                              initiallyConnectedProviders: [.ethereum, .solana], network: nil),
                mode: .switchAccount, review: try nativeReviewForTesting()
            ) { accounts, network in
                XCTAssertNil(network)
                decisions.append(accounts)
            }
            let controller = NativeAccountSelectionViewController(accountSelection: session,
                access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: manager,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
            let window = accountSelectionWindow(controller: controller)
            defer { window.close() }
            XCTAssertEqual(controller.presentation.primaryTitle, Strings.selectNetwork)
            if disconnect {
                XCTAssertEqual(controller.presentation.secondaryTitle, Strings.disconnect)
                controller.selectionActions.secondaryAction()
                XCTAssertEqual(decisions, [[]])
            } else {
                try clickAccountRow(1, in: controller.tableView, window: window)
                XCTAssertEqual(controller.presentation.primaryTitle, Strings.ok)
                controller.submit()
                XCTAssertEqual(decisions, [[solana]])
            }
        }
    }

    func testAccountPickerFitsLocalizedNetworkActionsAtWindowWidth() throws {
        let presentation = AccountSelectionPresentation(mode: .selectAccount)
        func size() -> NSSize {
            let actions = AccountSelectionActions(presentation: presentation, cancel: {}, disconnect: {}, selectNetwork: {}, submit: {})
            return NSHostingView(rootView: actions.frame(width: 250)).fittingSize
        }
        presentation.showsNetwork = false
        presentation.primaryTitle = "Selecteer netwerk"
        presentation.secondaryTitle = "Verbinding verbreken"
        let stacked = size()
        XCTAssertEqual(stacked.width, 250)
        XCTAssertGreaterThan(stacked.height, 80)
        XCTAssertLessThan(stacked.height, 160)

        presentation.primaryTitle = "OK"
        presentation.secondaryTitle = "Cancel"
        presentation.showsNetwork = true
        let horizontal = size()
        XCTAssertEqual(horizontal.width, stacked.width)
        XCTAssertLessThan(horizontal.height, stacked.height)
        XCTAssertEqual(horizontal.height, 62, accuracy: 3)
    }

    func testAccountSelectionUsesCompactNetworkButtonWithAccessibleIdentity() async throws {
        let template = try XCTUnwrap(AuthorityTestNetworks.resolver.network(chainId: 58_008))
        let network = EthereumNetwork(
            chainId: template.chainId,
            name: "\u{202e}Public Goods Network\u{2069}\nSepolia With A Very Long Custom Name",
            symbol: template.symbol,
            nativeCurrencyDecimals: template.nativeCurrencyDecimals,
            rpcEndpoint: template.rpcEndpoint,
            isTestnet: template.isTestnet,
            mightShowPrice: template.mightShowPrice,
            explorer: template.explorer
        )
        let identity = "\(network.chainIdHexString) · Public Goods Network\\nSepolia With A Very Long Custom Name"
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: network
        )
        let session = NativeAccountSelectionSession(
            action: action,
            mode: .selectAccount,
            review: try nativeReviewForTesting(),
            completion: { _, _ in }
        )
        let controller = NativeAccountSelectionViewController(accountSelection: session,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: WalletListServices.testing().wallets,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
        _ = controller.view
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertTrue(controller.presentation.showsNetwork)
        XCTAssertEqual(controller.presentation.networkName, identity)
        let button = NSHostingView(rootView: AccountNetworkButton(presentation: controller.presentation, select: {}))
        XCTAssertEqual(button.fittingSize.width, 32)
        let scroll = controller.list.scroll.frameInWallet(controller.view)
        XCTAssertGreaterThan(scroll.height, 0)
        XCTAssertGreaterThanOrEqual(controller.view.bounds.maxY - scroll.maxY, 60)
    }

    func testAccountSelectionSubmissionImmediatelyFencesControls() async throws {
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: AuthorityTestNetworks.resolver.network(chainId: 1)
        )
        var completionCount = 0
        let session = NativeAccountSelectionSession(
            action: action,
            mode: .selectAccount,
            review: try nativeReviewForTesting(),
            completion: { _, _ in completionCount += 1 }
        )
        let controller = NativeAccountSelectionViewController(accountSelection: session,
            access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: WalletListServices.testing().wallets,
            names: .unnamed, networks: Networks(resolver: AuthorityTestNetworks.resolver))
        _ = controller.view

        controller.cancel()
        controller.submit()

        XCTAssertEqual(completionCount, 1)
        XCTAssertFalse(controller.presentation.canSelectNetwork)
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertFalse(controller.presentation.canCancel)
        XCTAssertFalse(controller.tableView.isEnabled)
    }

    func testAccountSelectionQueriesDoNotChangeSelectedAccounts() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let original = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])

        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            let controller = try accountSelectionController(
                manager: manager,
                mode: mode,
                selectedAccounts: [original]
            )

            for _ in 0..<3 {
                XCTAssertFalse(controller.tableView(controller.tableView, shouldSelectRow: 2))
                XCTAssertEqual(controller.accountSelection.selectedAccounts, [original])
            }
        }
    }

    func testAccountSelectionClickSwitchesAndDeselectsOncePreservingOtherCoin() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let accounts = wallet.accounts.map {
            SpecificWalletAccount(walletId: wallet.id, account: $0)
        }

        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            let controller = try accountSelectionController(
                manager: manager,
                mode: mode,
                selectedAccounts: [accounts[0], accounts[2]]
            )
            let window = accountSelectionWindow(controller: controller)
            defer { window.close() }

            try clickAccountRow(2, in: controller.tableView, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[1], accounts[2]])

            // Keep synthesized single clicks outside AppKit's multi-click interval.
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            try clickAccountRow(2, in: controller.tableView, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[2]])

            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            try clickAccountRow(1, in: controller.tableView, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[0], accounts[2]])
            XCTAssertTrue(controller.presentation.canSubmit)
        }
    }

    func testAccountPickerCentersLongNamesBesideCheckboxAcrossRowReuse() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = try XCTUnwrap(controller.tableView)
        let row = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true) as? AccountCellView)
        let content = row.labelView

        func assertPickerLayout() throws {
            let button = try XCTUnwrap(row.selectionButton)
            content.rootView.title = "Long-term savings and retirement contributions account 0123"
            controller.view.layoutSubtreeIfNeeded()
            let checkbox = button.alignmentRect(forFrame: button.frame)
            let visible = row.convert(table.visibleRect, from: table)
            XCTAssertGreaterThanOrEqual(checkbox.minX, visible.minX)
            XCTAssertLessThanOrEqual(checkbox.maxX, visible.maxX)
            let rightToLeft = row.userInterfaceLayoutDirection == .rightToLeft
            let start = rightToLeft ? checkbox.maxX : row.bounds.minX
            let end = rightToLeft ? row.bounds.maxX : checkbox.minX
            XCTAssertEqual(content.frame.midX, (start + end) / 2, accuracy: 1)
            XCTAssertGreaterThanOrEqual(content.frame.minX - start, 7)
            XCTAssertGreaterThanOrEqual(end - content.frame.maxX, 7)
            let full = NSHostingView(rootView: content.rootView.fixedSize()).fittingSize
            XCTAssertLessThan(content.frame.width, full.width,
                              "Row \(row.bounds), visible \(visible), content \(content.frame), checkbox \(checkbox)")
        }

        try assertPickerLayout()
        row.setup(account: account, name: nil, isSelected: false, isDisabled: false)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertNil(row.selectionButton)
        XCTAssertEqual(content.frame.midX, row.bounds.midX, accuracy: 1)
        XCTAssertEqual(content.rootView.title, account.croppedAddress)

        row.setup(account: account, name: nil, isSelected: true, isDisabled: false) { _ in }
        try assertPickerLayout()
    }

    func testAccountPickerCheckboxesExposeApprovalSelectionIndependentlyOfKeyboardFocus() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let accounts = wallet.accounts.map { SpecificWalletAccount(walletId: wallet.id, account: $0) }
        let controller = try accountSelectionController(manager: manager, mode: .switchAccount,
            selectedAccounts: [accounts[0], accounts[2]])
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = controller.tableView
        func checkbox(at row: Int) throws -> NSButton {
            let view = table.rowView(atRow: row, makeIfNecessary: true) as? AccountCellView
            return try XCTUnwrap(view?.selectionButton)
        }

        table.selectRowIndexes([2], byExtendingSelection: false)
        XCTAssertEqual(table.selectedRow, 2)
        for (index, specific) in accounts.enumerated() {
            let button = try checkbox(at: index + 1)
            XCTAssertEqual(button.accessibilityRole(), .checkBox)
            let label = try XCTUnwrap(button.accessibilityLabel())
            XCTAssertTrue(label.contains(specific.account.coin.name))
            XCTAssertTrue(label.contains(specific.account.address))
            XCTAssertEqual((button.accessibilityValue() as? NSNumber)?.boolValue, index != 1)
        }
        XCTAssertTrue(try checkbox(at: 2).accessibilityPerformPress())
        await expectEventually { controller.accountSelection.selectedAccounts == [accounts[1], accounts[2]] }
        XCTAssertEqual(try checkbox(at: 1).state, .off)
        XCTAssertEqual(try checkbox(at: 2).state, .on)
        XCTAssertTrue(try checkbox(at: 2).accessibilityPerformPress())
        await expectEventually { controller.accountSelection.selectedAccounts == [accounts[2]] }
        XCTAssertEqual(table.selectedRow, 2)
        XCTAssertEqual(try checkbox(at: 2).state, .off)
        XCTAssertEqual(try checkbox(at: 3).state, .on)
        try clickAccountRow(1, in: table, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[0], accounts[2]])
        XCTAssertEqual(try checkbox(at: 1).state, .on)
        XCTAssertTrue(window.makeFirstResponder(table))
        try pressKey(" ", keyCode: 49, in: table, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[2]])
        XCTAssertEqual(try checkbox(at: 1).state, .off)
        XCTAssertEqual(try checkbox(at: 3).state, .on)
        XCTAssertFalse(controller.accountSelection.hasCompleted)
    }

    func testAccountPickerDisablesCheckboxesForOtherCoinsAndAfterSubmission() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let selected = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount,
            selectedAccounts: [selected], coinType: .ethereum)
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = controller.tableView
        let ethereum = try XCTUnwrap((table.rowView(atRow: 1, makeIfNecessary: true) as? AccountCellView)?.selectionButton)
        let solana = try XCTUnwrap((table.rowView(atRow: 3, makeIfNecessary: true) as? AccountCellView)?.selectionButton)
        XCTAssertTrue(ethereum.isEnabled)
        XCTAssertFalse(solana.isEnabled)
        XCTAssertFalse(solana.isAccessibilityEnabled())
        XCTAssertFalse(solana.accessibilityPerformPress())
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [selected])
        controller.submit()
        XCTAssertFalse(ethereum.isEnabled)
        XCTAssertFalse(ethereum.accessibilityPerformPress())
        XCTAssertFalse(solana.isEnabled)
    }

    func testInvalidatedMountedPickerRejectsCheckboxKeyboardAndMouseActions() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let selected = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let controller = try accountSelectionController(manager: manager, mode: .switchAccount,
            selectedAccounts: [selected], completion: { _, _ in XCTFail("Invalidated picker submitted a decision") })
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = controller.tableView
        table.selectRowIndexes([2], byExtendingSelection: false)
        let activate = try XCTUnwrap(table.keyboardActivation)
        let checked = try XCTUnwrap((table.rowView(atRow: 1, makeIfNecessary: true) as? AccountCellView)?.selectionButton)
        let unchecked = try XCTUnwrap((table.rowView(atRow: 2, makeIfNecessary: true) as? AccountCellView)?.selectionButton)
        XCTAssertTrue(checked.isEnabled && unchecked.isEnabled)
        XCTAssertTrue(controller.presentation.canSubmit)

        controller.accountSelection.review.invalidate()

        XCTAssertTrue(window.contentViewController === controller)
        XCTAssertFalse(table.isEnabled)
        XCTAssertNil(table.keyboardActivation)
        XCTAssertFalse(controller.presentation.canSubmit)
        XCTAssertFalse(controller.presentation.canCancel)
        XCTAssertFalse(controller.presentation.canSelectNetwork)
        for button in [checked, unchecked] {
            XCTAssertFalse(button.isEnabled)
            XCTAssertFalse(button.isAccessibilityEnabled())
            XCTAssertFalse(button.accessibilityPerformPress())
        }
        activate()
        try clickAccountRow(2, in: table, window: window)
        controller.submit()
        controller.cancel()
        XCTAssertEqual(checked.state, .on)
        XCTAssertEqual(unchecked.state, .off)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [selected])
        XCTAssertFalse(controller.accountSelection.hasCompleted)

        controller.viewDidAppear()
        await assertWalletReload(manager)
        table.reloadData()
        let rebuilt = try XCTUnwrap((table.rowView(atRow: 2, makeIfNecessary: true) as? AccountCellView)?.selectionButton)
        XCTAssertFalse(rebuilt.isEnabled)
        XCTAssertFalse(rebuilt.accessibilityPerformPress())
        XCTAssertEqual(rebuilt.state, .off)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [selected])
    }

    func testInvalidatedPickerCannotReenableStoreRetryOnReappearance() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        XCTAssertTrue(controller.list.status?.canRetry == true)

        controller.accountSelection.review.invalidate()
        controller.viewDidAppear()

        XCTAssertFalse(controller.list.status?.canRetry == true)
        XCTAssertFalse(controller.presentation.canCancel)
    }

    func testConnectButtonStaysBoundToTheDisplayedAccountsAndNetwork() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let first = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let second = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[1])
        let network = try XCTUnwrap(AuthorityTestNetworks.resolver.network(chainId: 10))
        var decisions = [[SpecificWalletAccount]?]()
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount,
            selectedAccounts: [first], coinType: .ethereum) { accounts, chosen in
                XCTAssertEqual(chosen, network)
                decisions.append(accounts)
            }
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }

        let firstAccountAction = controller.selectionActions.primaryAction
        try clickAccountRow(2, in: controller.tableView, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [second])
        firstAccountAction()
        guard decisions.isEmpty else { return XCTFail("An earlier button connected a different account") }

        let firstNetworkAction = controller.selectionActions.primaryAction
        controller.selectNetwork()
        guard await expectEventually({ window.attachedSheet != nil }) else { return }
        controller.completeNetworkSelection(network)
        guard await expectEventually({ window.attachedSheet == nil }) else { return }
        firstNetworkAction()
        XCTAssertTrue(decisions.isEmpty)
        controller.selectionActions.primaryAction()
        XCTAssertEqual(decisions, [[second]])
    }

    func testApplicationReturnInFocusedPickerChangesSelectionWithoutApproving() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let first = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let second = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[1])
        var decisions = [[SpecificWalletAccount]?]()
        let controller = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [first]) {
            accounts, _ in decisions.append(accounts)
        }
        let owner = Window.makeController()
        let window = try XCTUnwrap(owner.window)
        defer { owner.close() }
        owner.bindAccess(controller.walletAccess.controller, unlock: {})
        owner.installProtectedContent(controller, access: controller.walletAccess)
        Window.activateWindow(window)
        guard await expectEventually({ window.isKeyWindow }) else { return }
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 250, height: 468))
        let table = controller.tableView
        XCTAssertTrue(window.makeFirstResponder(table))
        try pressDownArrow(in: table, window: window)
        XCTAssertEqual(table.selectedRow, 2)
        try sendKeyToWindow("\r", keyCode: 36, window: window, throughApplication: true)
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertTrue(table.isEnabled)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [second])
        try sendKeyToWindow("\r", keyCode: 36, window: window, isRepeat: true, throughApplication: true)
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [second])
        XCTAssertTrue(window.makeFirstResponder(nil))
        try sendKeyToWindow("\r", keyCode: 36, window: window, throughApplication: true)
        await expectEventually { decisions.count == 1 }
        XCTAssertEqual(decisions, [[second]])
    }

    func testAccountPickerKeyboardNavigatesAndActivatesWithoutSubmitting() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let accounts = wallet.accounts.map {
            SpecificWalletAccount(walletId: wallet.id, account: $0)
        }
        for mode in [NativeAccountSelectionMode.selectAccount, .switchAccount] {
            let controller = try accountSelectionController(manager: manager, mode: mode, selectedAccounts: [])
            let window = accountSelectionWindow(controller: controller)
            defer { window.close() }
            let table = try XCTUnwrap(controller.tableView)
            XCTAssertTrue(window.makeFirstResponder(table))
            XCTAssertFalse(controller.presentation.canSubmit)

            try pressDownArrow(in: table, window: window)
            XCTAssertEqual(table.selectedRow, 1)
            let focusedRow = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true))
            XCTAssertEqual(focusedRow.interiorBackgroundStyle, .normal)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
            try pressKey(" ", keyCode: 49, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[0]])
            XCTAssertTrue(controller.presentation.canSubmit)

            try pressDownArrow(in: table, window: window)
            XCTAssertEqual(table.selectedRow, 2)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[0]])
            try pressKey("\r", keyCode: 36, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[1]])
            XCTAssertTrue(table.isEnabled)

            try pressDownArrow(in: table, window: window)
            try pressKey(" ", keyCode: 49, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[1], accounts[2]])
            try pressKey(" ", keyCode: 49, in: table, window: window, isRepeat: true)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[1], accounts[2]])
            try pressKey(" ", keyCode: 49, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[1]])

            try pressKey("\u{f700}", keyCode: 126, in: table, window: window)
            XCTAssertEqual(table.selectedRow, 2)
            try pressKey("\u{3}", keyCode: 76, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
            XCTAssertFalse(controller.presentation.canSubmit)
        }
    }

    func testAccountPickerKeyboardSkipsDisabledCoinsAndFollowsMouseFocus() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let account = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let controller = try accountSelectionController(
            manager: manager,
            mode: .selectAccount,
            selectedAccounts: [account],
            coinType: .ethereum
        )
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let table = try XCTUnwrap(controller.tableView)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertEqual(table.selectedRow, 1)

        try pressDownArrow(in: table, window: window)
        try pressDownArrow(in: table, window: window)
        XCTAssertEqual(table.selectedRow, controller.numberOfRows(in: table) - 1)
        try pressKey("\u{f700}", keyCode: 126, in: table, window: window)
        XCTAssertEqual(table.selectedRow, 2)
        try pressKey(" ", keyCode: 49, in: table, window: window)
        try clickAccountRow(1, in: controller.tableView, window: window, targetWindowOnly: true)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [account])
        try pressKey(" ", keyCode: 49, in: table, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
        XCTAssertFalse(controller.presentation.canSubmit)

        controller.accountSelection.review.invalidate()
        XCTAssertFalse(table.isEnabled)
        XCTAssertNil(table.keyboardActivation)
        try sendKeyToWindow(" ", keyCode: 49, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
    }

    func testAccountSelectionClickIgnoresOtherCoinAndCanClearSelection() async throws {
        let manager = try await accountSelectionWalletsManager()
        let wallet = try XCTUnwrap(manager.wallets.first)
        let original = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[0])
        let replacement = SpecificWalletAccount(walletId: wallet.id, account: wallet.accounts[1])
        let controller = try accountSelectionController(
            manager: manager,
            mode: .selectAccount,
            selectedAccounts: [original],
            coinType: .ethereum
        )
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }

        try clickAccountRow(3, in: controller.tableView, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [original])

        try clickAccountRow(2, in: controller.tableView, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [replacement])
        XCTAssertTrue(controller.presentation.canSubmit)

        try clickAccountRow(2, in: controller.tableView, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
        XCTAssertFalse(controller.presentation.canSubmit)
    }

    func testAccountSelectionTeardownFencesNavigationAndClosesItsSheet() async throws {
        let controller = try accountSelectionController(
            manager: try await accountSelectionWalletsManager(), mode: .selectAccount, selectedAccounts: []
        )
        let window = accountSelectionWindow(controller: controller)
        defer { window.close() }
        let sheet = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(sheet) { _ in }
        controller.accountSelection.review.invalidate()
        controller.accountSelection.review.invalidate()
        XCTAssertFalse(controller.responds(to: NSSelectorFromString("didClickImportAccount")))
        XCTAssertNil(controller.tableView.menu)
        XCTAssertNil(controller.tableView.menuSource)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.contentViewController === controller)
    }
}

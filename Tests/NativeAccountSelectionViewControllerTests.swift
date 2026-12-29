import WalletDomain
@testable import WalletAuthority
import AppKit
import Security
import XCTest
@testable import Big_Wallet

@MainActor
final class NativeAccountSelectionViewControllerTests: XCTestCase {
    func testNetworkSheetCanDismissAfterStoreFailureWithoutApplyingASelection() async throws {
        let replacementNetwork = try XCTUnwrap(ApplicationServices.shared.networks.network(chainId: 10))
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
            controller.networkButtonTapped(controller.networkButton)
            let sheet = try XCTUnwrap(window.attachedSheet)
            reader.attributesStatus = errSecInteractionNotAllowed
            await assertWalletReload(manager, succeeds: false)
            XCTAssertTrue(window.attachedSheet === sheet)
            XCTAssertFalse(controller.networkButton.isEnabled)

            controller.completeNetworkSelection(proposedNetwork)

            await expectEventually { window.attachedSheet == nil }
            XCTAssertEqual(controller.accountSelection.network, originalNetwork)
            XCTAssertFalse(controller.accountSelection.hasCompleted)
            XCTAssertTrue(controller.accountSelection.review.isActive)
            XCTAssertTrue(controller.content.loadRetryButton?.isEnabled == true)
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
        XCTAssertFalse(controller.primaryButton.isEnabled)
        XCTAssertTrue(controller.secondaryButton.isEnabled)
        XCTAssertEqual(controller.secondaryButton.title, Strings.cancel)
        XCTAssertTrue(controller.content.loadRetryButton?.isEnabled == true)
        controller.didClickPrimaryButton(controller.primaryButton)
        XCTAssertTrue(decisions.isEmpty)

        controller.didClickSecondaryButton(controller.secondaryButton)
        XCTAssertEqual(decisions.count, 1)
        XCTAssertNil(decisions.first!)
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
        controller.content.loadRetryButton?.performClick(nil)
        await expectEventually { manager.isStoreReady && controller.tableView.numberOfRows > 0 }

        XCTAssertTrue(controller.accountSelection === session)
        XCTAssertTrue(session.review.isActive)
        XCTAssertFalse(session.hasCompleted)
        XCTAssertTrue(controller.content.loadStatusView?.isHidden == true)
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
        XCTAssertTrue(controller.primaryButton.isEnabled)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(controller.tableView.numberOfRows, 4)
        XCTAssertFalse(controller.primaryButton.isEnabled)
        controller.didClickPrimaryButton(controller.primaryButton)
        XCTAssertTrue(decisions.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData[ids[0]] = Data()
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.corrupt))
        XCTAssertEqual(controller.tableView.numberOfRows, 2)
        let recoveryRow = try XCTUnwrap(controller.tableView(
            controller.tableView, rowViewForRow: 1) as? AccountCellView)
        XCTAssertEqual(recoveryRow.addressTextField.alphaValue, 0.4)
        XCTAssertFalse(controller.primaryButton.isEnabled)
        XCTAssertFalse(controller.tableView(controller.tableView, shouldSelectRow: 1))
        controller.didClickPrimaryButton(controller.primaryButton)
        XCTAssertTrue(decisions.isEmpty)

        reader.walletData[ids[1]] = Data()
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        XCTAssertFalse(controller.primaryButton.isEnabled)
        XCTAssertTrue(controller.secondaryButton.isEnabled)
        XCTAssertTrue(controller.content.loadRetryButton?.isEnabled == true)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)
        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertEqual(controller.tableView.numberOfRows, 0)
        controller.didClickPrimaryButton(controller.primaryButton)
        XCTAssertTrue(decisions.isEmpty)

        reader.attributesStatus = errSecSuccess
        reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, data) })
        controller.content.loadRetryButton?.performClick(nil)
        await expectEventually { manager.isStoreReady && controller.tableView.numberOfRows == 5 }
        XCTAssertTrue(controller.accountSelection === session)
        XCTAssertTrue(session.review.isActive)
        XCTAssertFalse(session.hasCompleted)
        XCTAssertEqual(session.selectedAccounts, [selected])
        XCTAssertTrue(controller.primaryButton.isEnabled)

        session.review.invalidate()
        controller.didClickPrimaryButton(controller.primaryButton)
        XCTAssertTrue(decisions.isEmpty)
    }

    func testControllersLoadIndependentInstancesOfTheSharedAccountView() async throws {
        let manager = try await accountSelectionWalletsManager()
        let selection = try accountSelectionController(manager: manager, mode: .selectAccount, selectedAccounts: [])
        let management = try managementController(manager: manager)
        XCTAssertFalse(selection.content === management.content)
        XCTAssertFalse(selection.tableView === management.tableView)
        XCTAssertEqual(selection.content.frame.size, management.content.frame.size)
        XCTAssertGreaterThanOrEqual(selection.content.accountsListBottomConstraint.constant, 62)
        XCTAssertEqual(management.content.accountsListBottomConstraint.constant, 0)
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

            XCTAssertTrue(controller.content.addButton.isHidden)
            XCTAssertNil(controller.tableView.menu)
            XCTAssertNil(controller.tableView.menuSource)
            XCTAssertFalse((controller as AnyObject) is any TableViewMenuSource)
            XCTAssertFalse((controller as AnyObject) is any AccountsHeaderDelegate)
            XCTAssertFalse(header.titleButton.isEnabled)
            XCTAssertNil(header.titleButton.image)
            header.titleButtonTapped(header.titleButton)
            XCTAssertNil(controller.content.addButton.target)
            XCTAssertNil(controller.content.addButton.action)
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
        replies[0].resolve(true)
        await expectEventually { controller.tableView(controller.tableView, rowViewForRow: manageRow)?.alphaValue == 1 }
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
            XCTAssertFalse(controller.content.websiteNameStackView.isHidden)
            XCTAssertEqual(controller.content.websiteNameLabel.stringValue, origin)
            XCTAssertEqual(controller.content.websiteNameLabel.toolTip, origin)
            XCTAssertEqual(controller.content.websiteNameLabel.lineBreakMode, .byTruncatingMiddle)
            XCTAssertTrue(controller.content.websiteNameLabel.isSelectable)
            XCTAssertEqual(controller.content.websiteNameStackView.arrangedSubviews.count, 1)
            XCTAssertTrue(controller.content.websiteNameStackView.arrangedSubviews.first === controller.content.websiteNameLabel)
            XCTAssertEqual(controller.titleLabel.stringValue,
                           (mode == .selectAccount ? Strings.selectAccount : Strings.switchAccount)
                            .replacingOccurrences(of: " ", with: "\n"))
            XCTAssertFalse(controller.primaryButton.isEnabled)
            XCTAssertTrue(controller.content.addButton.isHidden)
            XCTAssertEqual(controller.numberOfRows(in: controller.tableView), 2)
            let guidance = try XCTUnwrap(controller.tableView(controller.tableView, rowViewForRow: 0))
            XCTAssertTrue(guidance.subviews.contains {
                ($0 as? NSTextField)?.stringValue == Strings.manageWalletsToConnect
            })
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
        XCTAssertTrue(controller.primaryButton.isEnabled)
        XCTAssertEqual(submissions, 0)

        key.removeAccountForCoinDerivationPath(coin: account.coin, derivationPath: account.derivationPath)
        reader.walletData[walletID] = try XCTUnwrap(key.exportJSON())
        await manager.handleExternalWalletStoreChange().value
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
        XCTAssertFalse(controller.primaryButton.isEnabled)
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

        let controller = NativeAccountSelectionViewController(accountSelection: session, access: NativeWalletAccess(try unlockedWalletAccessForTesting()))
        _ = controller.view
        XCTAssertEqual(controller.titleLabel.stringValue, Strings.switchAccount.replacingOccurrences(of: " ", with: "\n"))
    }

    func testAccountSelectionCompletionUsesSessionNetwork() async throws {
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: ApplicationServices.shared.networks.network(chainId: 1)
        )
        let changedNetwork = try XCTUnwrap(ApplicationServices.shared.networks.network(chainId: 10))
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
        let chosen = try XCTUnwrap(ApplicationServices.shared.networks.network(chainId: 10))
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
                access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: manager)
            let owner = Window.showNew(closeOthers: false, activates: false)
            let window = try XCTUnwrap(owner.window)
            defer { owner.close() }
            owner.bindAccess(controller.walletAccess.controller, unlock: {})
            owner.installProtectedContent(controller, access: controller.walletAccess)
            Window.activateWindow(window)
            guard await expectEventually({ window.isKeyWindow }) else { return }
            XCTAssertNil(session.network)
            XCTAssertFalse(session.canSubmitSelection())
            XCTAssertTrue(controller.networkButton.isHidden)
            XCTAssertTrue(controller.primaryButton.isEnabled)
            XCTAssertEqual(controller.primaryButton.title, Strings.selectNetwork)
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
            XCTAssertEqual(controller.primaryButton.title, Strings.selectNetwork)

            controller.primaryButton.performClick(nil)
            guard await expectEventually({ window.attachedSheet != nil }) else { return }
            controller.completeNetworkSelection(chosen)
            await expectEventually { window.attachedSheet == nil }
            XCTAssertTrue(decisions.isEmpty)
            XCTAssertTrue(session.canSubmitSelection())
            XCTAssertEqual(controller.primaryButton.title, mode == .selectAccount ? Strings.connect : Strings.ok)
            XCTAssertFalse(controller.networkButton.isHidden)
            XCTAssertEqual(controller.networkButton.toolTip, ApprovalTextSanitizer.networkLabel(chosen))
            controller.primaryButton.performClick(nil)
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
                access: NativeWalletAccess(try unlockedWalletAccessForTesting()), walletsManager: manager)
            let window = accountSelectionWindow(controller: controller)
            defer { window.close() }
            XCTAssertEqual(controller.primaryButton.title, Strings.selectNetwork)
            if disconnect {
                XCTAssertEqual(controller.secondaryButton.title, Strings.disconnect)
                controller.secondaryButton.performClick(nil)
                XCTAssertEqual(decisions, [[]])
            } else {
                try clickAccountRow(1, in: controller.tableView, window: window)
                XCTAssertEqual(controller.primaryButton.title, Strings.ok)
                controller.primaryButton.performClick(nil)
                XCTAssertEqual(decisions, [[solana]])
            }
        }
    }

    func testAccountPickerFitsLocalizedNetworkActionsAtWindowWidth() throws {
        let content: AccountsListView = AccountsListView.load()
        let stack = try XCTUnwrap(content.bottomButtonsStackView)
        let scroll = try XCTUnwrap(content.tableView.enclosingScrollView)
        let primary = try XCTUnwrap(content.primaryButton)
        let secondary = try XCTUnwrap(content.secondaryButton)
        XCTAssertEqual(content.bounds.width, 250)
        let originalSize = content.bounds.size
        content.networkButton.isHidden = true
        primary.title = "Selecteer netwerk"
        secondary.title = "Verbinding verbreken"
        content.updateSelectionButtonLayout()
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(stack.orientation, .vertical)
        XCTAssertEqual(content.bounds.size, originalSize)
        XCTAssertGreaterThan(content.accountsListBottomConstraint.constant, 62)
        XCTAssertFalse(scroll.frame.intersects(stack.frame))
        XCTAssertTrue(content.bounds.contains(stack.frame))
        XCTAssertFalse(primary.frame.intersects(secondary.frame))
        for button in [primary, secondary] {
            XCTAssertGreaterThanOrEqual(button.alignmentRect(forFrame: button.frame).width + 1, button.intrinsicContentSize.width)
        }
        let stackedHeight = scroll.frame.height

        primary.title = "OK"
        secondary.title = "Cancel"
        content.networkButton.isHidden = false
        content.updateSelectionButtonLayout()
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(stack.orientation, .horizontal)
        XCTAssertEqual(content.bounds.size, originalSize)
        XCTAssertEqual(content.accountsListBottomConstraint.constant, 62)
        XCTAssertGreaterThan(scroll.frame.height, stackedHeight)
        XCTAssertFalse(scroll.frame.intersects(stack.frame))
        XCTAssertEqual(content.networkButton.frame.width, 32)
    }

    func testAccountSelectionUsesCompactNetworkButtonWithAccessibleIdentity() async throws {
        let template = try XCTUnwrap(ApplicationServices.shared.networks.network(chainId: 58_008))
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
        let controller = NativeAccountSelectionViewController(accountSelection: session, access: NativeWalletAccess(try unlockedWalletAccessForTesting()))
        _ = controller.view
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertTrue(controller.networkButton.title.isEmpty)
        XCTAssertEqual(controller.networkButton.imagePosition, .imageOnly)
        XCTAssertNotNil(controller.networkButton.image)
        XCTAssertEqual(controller.networkButton.toolTip, identity)
        XCTAssertEqual(
            controller.networkButton.accessibilityValue() as? String,
            identity
        )
        XCTAssertTrue(
            controller.content.bottomButtonsStackView.arrangedSubviews.contains(
                controller.networkButton
            )
        )
        XCTAssertEqual(controller.networkButton.frame.width, 32)
        let scroll = try XCTUnwrap(controller.tableView.enclosingScrollView)
        XCTAssertFalse(scroll.frame.intersects(controller.content.bottomButtonsStackView.frame))
    }

    func testAccountSelectionSubmissionImmediatelyFencesControls() async throws {
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: ApplicationServices.shared.networks.network(chainId: 1)
        )
        var completionCount = 0
        let session = NativeAccountSelectionSession(
            action: action,
            mode: .selectAccount,
            review: try nativeReviewForTesting(),
            completion: { _, _ in completionCount += 1 }
        )
        let controller = NativeAccountSelectionViewController(accountSelection: session, access: NativeWalletAccess(try unlockedWalletAccessForTesting()))
        _ = controller.view

        controller.didClickSecondaryButton(controller.secondaryButton as Any)
        controller.didClickPrimaryButton(controller.primaryButton as Any)

        XCTAssertEqual(completionCount, 1)
        XCTAssertFalse(controller.content.addButton.isEnabled)
        XCTAssertFalse(controller.networkButton.isEnabled)
        XCTAssertFalse(controller.primaryButton.isEnabled)
        XCTAssertFalse(controller.secondaryButton.isEnabled)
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
            XCTAssertTrue(controller.primaryButton.isEnabled)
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
        let label = try XCTUnwrap(row.addressTextField)
        let content = try XCTUnwrap(label.superview)

        func assertPickerLayout() throws {
            let button = try XCTUnwrap(row.selectionButton)
            label.stringValue = "Long-term savings and retirement contributions account 0123"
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
            XCTAssertLessThan(label.alignmentRect(forFrame: label.frame).width, label.intrinsicContentSize.width,
                              "Row \(row.bounds), visible \(visible), content \(content.frame), checkbox \(checkbox)")
            XCTAssertEqual(label.lineBreakMode, .byTruncatingMiddle)
        }

        try assertPickerLayout()
        row.setup(account: account, walletId: wallet.id, isSelected: false, isDisabled: false)
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertNil(row.selectionButton)
        XCTAssertEqual(content.frame.midX, row.bounds.midX, accuracy: 1)
        XCTAssertEqual(label.lineBreakMode, .byClipping)

        row.setup(account: account, walletId: wallet.id, isSelected: true, isDisabled: false) { _ in }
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
        controller.didClickPrimaryButton(controller.primaryButton)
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
        XCTAssertTrue(controller.primaryButton.isEnabled)

        controller.accountSelection.review.invalidate()

        XCTAssertTrue(window.contentViewController === controller)
        XCTAssertFalse(table.isEnabled)
        XCTAssertNil(table.keyboardActivation)
        XCTAssertFalse(controller.primaryButton.isEnabled)
        XCTAssertFalse(controller.secondaryButton.isEnabled)
        XCTAssertFalse(controller.networkButton.isEnabled)
        for button in [checked, unchecked] {
            XCTAssertFalse(button.isEnabled)
            XCTAssertFalse(button.isAccessibilityEnabled())
            XCTAssertFalse(button.accessibilityPerformPress())
        }
        activate()
        try clickAccountRow(2, in: table, window: window)
        controller.didClickPrimaryButton(controller.primaryButton)
        controller.didClickSecondaryButton(controller.secondaryButton)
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
        let retry = try XCTUnwrap(controller.content.loadRetryButton)
        XCTAssertTrue(retry.isEnabled)

        controller.accountSelection.review.invalidate()
        controller.viewDidAppear()

        XCTAssertFalse(retry.isEnabled)
        XCTAssertFalse(controller.secondaryButton.isEnabled)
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
            XCTAssertFalse(controller.primaryButton.isEnabled)

            try pressDownArrow(in: table, window: window)
            XCTAssertEqual(table.selectedRow, 1)
            let focusedRow = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true))
            XCTAssertEqual(focusedRow.interiorBackgroundStyle, .normal)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
            try pressKey(" ", keyCode: 49, in: table, window: window)
            XCTAssertEqual(controller.accountSelection.selectedAccounts, [accounts[0]])
            XCTAssertTrue(controller.primaryButton.isEnabled)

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
            XCTAssertFalse(controller.primaryButton.isEnabled)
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
        XCTAssertFalse(controller.primaryButton.isEnabled)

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
        XCTAssertTrue(controller.primaryButton.isEnabled)

        try clickAccountRow(2, in: controller.tableView, window: window)
        XCTAssertEqual(controller.accountSelection.selectedAccounts, [])
        XCTAssertFalse(controller.primaryButton.isEnabled)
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

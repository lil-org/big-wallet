#if os(iOS) || os(visionOS)
import UIKit
import SwiftUI
import Security
import Synchronization
import LocalAuthentication
import XCTest
import WalletDomain
@testable import WalletAuthority
@testable import Big_Wallet

@MainActor
final class MobileWalletAccessTests: XCTestCase {
    func testCustomNetworkRecoveryRequiresConfirmationAndUsesCapturedAccess() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let session = try host.controller.requireCurrentAccess()
        let recovery = CustomNetworkRecovery(archive: Data([1, 2, 3]))
        var preparations = 0
        var resets = 0
        host.controller.prepareCustomNetworkRecovery = { access in
            XCTAssertTrue(access === session)
            preparations += 1
            return recovery
        }
        host.controller.recoverCustomNetworks = { token, access in
            XCTAssertEqual(token.archive, recovery.archive)
            XCTAssertTrue(access === session)
            resets += 1
        }

        host.controller.repairCustomNetworks()
        host.controller.repairCustomNetworks()
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.resetCustomNetworks
        }
        let confirmation = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(confirmation.message, Strings.customNetworkRecoveryExplanation)
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(resets, 0)
        host.controller.completeCustomNetworkRecoveryConfirmation(true)

        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReset
        }
        XCTAssertEqual(resets, 1)
    }

    func testHealthyCustomNetworksDoNotOfferAReset() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        host.controller.prepareCustomNetworkRecovery = { _ in nil }
        host.controller.recoverCustomNetworks = { _, _ in XCTFail("Healthy networks were reset") }

        host.controller.repairCustomNetworks()

        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReady
        }
        XCTAssertEqual((host.controller.presentedViewController as? UIAlertController)?.message, Strings.customNetworksNoRepairNeeded)
    }

    func testPendingRenameAllowsCustomNetworkInspection() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        let gate = TestGate<Void>()
        defer { gate.resolve(()); host.close() }
        let entered = expectation(description: "Name save started")
        let saved = expectation(description: "Name save completed")
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { _ in
            entered.fulfill()
            await gate.wait()
            try Task.checkCancellation()
            saved.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        host.controller.prepareCustomNetworkRecovery = { _ in nil }

        host.controller.repairCustomNetworks()

        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReady
        }
        gate.resolve(())
        await fulfillment(of: [saved], timeout: 3)
    }

    func testCustomNetworkRecoveryCancelsPendingAuthenticationAndBlocksNewExports() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let challenge = try await host.manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        let inspection = TestGate<Void>()
        defer { inspection.resolve(()) }
        let inspected = expectation(description: "Network inspection started")
        var authentications = 0
        host.controller.authenticate = { [authentication = host.authentication] _, _, _, challenge in
            authentications += 1
            return await authentication.run(challenge)
        }
        host.controller.prepareCustomNetworkRecovery = { _ in
            inspected.fulfill()
            await inspection.wait()
            return nil
        }
        try await host.begin(.export)

        host.controller.repairCustomNetworks()

        await fulfillment(of: [inspected, host.authentication.cancelled], timeout: 3)
        XCTAssertFalse(host.controller.validateSecretPresentation())
        XCTAssertNil(host.controller.beginSecretPresentation())
        host.controller.didTapExportWallet(wallet, specificAccount: nil)
        host.controller.authenticateForExport(wallet, specificAccount: nil)
        host.controller.showKey(wallet: wallet, specificAccount: nil, authorization: grant)
        host.authentication.complete()
        await fulfillment(of: [host.authentication.returned], timeout: 3)
        XCTAssertEqual(authentications, 1)
        XCTAssertFalse(grant.consume(authorityID: challenge.authorityID, purpose: challenge.purpose))
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertNil(host.controller.presentedViewController)

        inspection.resolve(())
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReady
        }
    }

    func testCustomNetworkRecoveryCancelsPendingSecretExport() async throws {
        let export = HeldMobileWalletInventory()
        let shouldHold = Mutex(false)
        let exportReturned = expectation(description: "Cancelled export read returned")
        let host = try await MobileWalletOperationHost(prepareWalletRead: { _ in
            guard !Thread.isMainThread, shouldHold.withLock({ pending in
                defer { pending = false }
                return pending
            }) else { return }
            export.waitIfHeld()
            XCTAssertTrue(Task.isCancelled)
            exportReturned.fulfill()
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { export.release(); host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let challenge = try await host.manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        let token = try XCTUnwrap(host.controller.beginSecretPresentation())
        let inspection = TestGate<Void>()
        defer { inspection.resolve(()) }
        let inspected = expectation(description: "Network inspection started")
        host.controller.prepareCustomNetworkRecovery = { _ in
            inspected.fulfill()
            await inspection.wait()
            return nil
        }
        export.holdNextRead()
        shouldHold.withLock { $0 = true }
        host.controller.showKey(wallet: wallet, specificAccount: nil, authorization: grant, initialBackupToken: token)
        await fulfillment(of: [export.entered], timeout: 3)

        host.controller.repairCustomNetworks()

        await fulfillment(of: [inspected], timeout: 3)
        XCTAssertFalse(host.controller.secretPresentation.validate(token))
        export.release()
        await fulfillment(of: [exportReturned], timeout: 3)
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertNil(host.controller.presentedViewController)
        inspection.resolve(())
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReady
        }
        XCTAssertNil(host.controller.secretPresentation.alert)
    }

    func testCustomNetworkRecoveryStopsWhenSecretRetirementLocksAccess() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let token = try XCTUnwrap(host.controller.beginSecretPresentation { [access = host.access.access] in
            access.lock(reason: .background)
        })
        host.controller.prepareCustomNetworkRecovery = { _ in
            XCTFail("Recovery continued after secret retirement locked access")
            return nil
        }
        host.controller.recoverCustomNetworks = { _, _ in XCTFail("A retired repair reset networks") }

        host.controller.repairCustomNetworks()

        await Task.yield()
        XCTAssertTrue(host.access.access.isLocked)
        XCTAssertFalse(host.controller.secretPresentation.validate(token))
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testPendingCustomNetworkRecoveryIsCancelledOnLockOrDisappearance() async throws {
        for lock in [false, true] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let gate = TestGate<Void>()
            defer { gate.resolve(()) }
            let entered = expectation(description: "Recovery inspection started")
            let returned = expectation(description: "Recovery inspection returned")
            host.controller.prepareCustomNetworkRecovery = { _ in
                entered.fulfill()
                await gate.wait()
                XCTAssertTrue(Task.isCancelled)
                returned.fulfill()
                return CustomNetworkRecovery(archive: Data())
            }
            host.controller.recoverCustomNetworks = { _, _ in XCTFail("A retired repair reset networks") }
            host.controller.repairCustomNetworks()
            await fulfillment(of: [entered], timeout: 3)
            if lock {
                host.access.access.lock(reason: .background)
                try host.access.unlock()
            } else {
                host.controller.simulateAppearance(false)
            }
            gate.resolve(())
            await fulfillment(of: [returned], timeout: 3)
            await Task.yield()
            XCTAssertNil(host.controller.presentedViewController)
        }
    }

    func testCustomNetworkResetConfirmationCannotOutliveWalletAccess() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        host.controller.prepareCustomNetworkRecovery = { _ in CustomNetworkRecovery(archive: Data()) }
        host.controller.recoverCustomNetworks = { _, _ in XCTFail("Stale confirmation reset networks") }
        host.controller.repairCustomNetworks()
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.resetCustomNetworks
        }

        host.access.access.lock(reason: .background)
        try host.access.unlock()
        host.controller.completeCustomNetworkRecoveryConfirmation(true)

        await expectEventually { host.controller.presentedViewController == nil }
    }

    func testCustomNetworkRepairReportsTemporaryCredentialFailureBeforeInspection() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        host.access.keychain.readStatus = errSecInteractionNotAllowed
        host.controller.prepareCustomNetworkRecovery = { _ in
            XCTFail("Inspected networks without a verified credential")
            return nil
        }

        host.controller.repairCustomNetworks()

        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworkRecoveryFailed
        }
        XCTAssertEqual((host.controller.presentedViewController as? UIAlertController)?.message, Strings.customNetworkRecoveryRetry)
        XCTAssertTrue(host.controller.validateCurrentAccess())
    }

    func testCustomNetworkRecoveryFailureOffersAFreshRetry() async throws {
        for failure in [CustomNetworkRecoveryError.changed, .unavailable] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            var preparations = 0
            host.controller.prepareCustomNetworkRecovery = { _ in
                preparations += 1
                return CustomNetworkRecovery(archive: Data())
            }
            host.controller.recoverCustomNetworks = { _, _ in throw failure }
            host.controller.repairCustomNetworks()
            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.resetCustomNetworks
            }
            host.controller.completeCustomNetworkRecoveryConfirmation(true)
            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworkRecoveryFailed
            }
            let alert = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
            let message = switch failure {
            case .changed: Strings.customNetworkRecoveryChanged
            case .unavailable: Strings.customNetworkRecoveryRetry
            }
            XCTAssertEqual(alert.message, message)
            await withCheckedContinuation { continuation in
                alert.dismissAfterCurrentTransition(animated: false) { continuation.resume() }
            }
            host.controller.prepareCustomNetworkRecovery = { _ in preparations += 1; return nil }

            host.controller.repairCustomNetworks()

            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.customNetworksReady
            }
            XCTAssertEqual(preparations, 2)
        }
    }

    func testConfirmingUnchangedNameSkipsTheWrite() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        for initialName in [nil, "Savings"] as [String?] {
            host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: initialName, to: initialName ?? "") { _ in
                XCTFail("An unchanged name was saved")
            }
        }
    }

    func testRenameConfirmationRenewsAccessOnlyAtTheTap() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let session = try host.controller.requireCurrentAccess()
        let gate = TestGate<Void>()
        defer { gate.resolve(()) }
        let entered = expectation(description: "Name save started")
        var savedWith: WalletAccessSession?
        host.access.advance(by: .seconds(899))
        let before = host.access.scheduler.expirations.count
        host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: "Savings", to: "") { session in
            entered.fulfill()
            await gate.wait()
            try Task.checkCancellation()
            savedWith = session
        }
        XCTAssertEqual(host.access.scheduler.expirations.count, before + 1)
        XCTAssertNil(savedWith)
        await fulfillment(of: [entered], timeout: 3)

        host.access.advance(by: .seconds(400))
        gate.resolve(())
        await expectEventually { savedWith === session }
        XCTAssertEqual(host.access.scheduler.expirations.count, before + 1)
        host.access.advance(by: .seconds(500))
        XCTAssertFalse(host.controller.validateCurrentAccess())
    }

    func testRenameReportsTemporaryCredentialFailureAndAllowsRetry() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let session = try host.controller.requireCurrentAccess()
        host.access.keychain.readStatus = errSecInteractionNotAllowed
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { _ in
            XCTFail("Saved a name without a verified credential")
        }
        await expectEventually { host.controller.presentation.showsNameFailure }

        host.access.keychain.readStatus = nil
        var savedWith: WalletAccessSession?
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { savedWith = $0 }
        await expectEventually { savedWith === session }
        XCTAssertFalse(host.controller.presentation.showsNameFailure)
    }

    func testRenameReportsStoreFailureOnlyForCurrentSession() async throws {
        for lock in [false, true] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            host.reader.attributesStatus = errSecInteractionNotAllowed
            await assertWalletReload(host.manager, succeeds: false)
            host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: nil, to: "Savings") { _ in
                XCTFail("A rename ran after the wallet store failed")
            }
            if lock { host.access.access.lock(reason: .background) }
            if lock { try await Task.sleep(for: .milliseconds(200)) }
            else { await expectEventually { host.controller.presentation.showsNameFailure } }
            XCTAssertEqual(host.controller.presentation.showsNameFailure, !lock)
            XCTAssertNil(host.controller.presentedViewController)
        }
    }

    func testQueuedRenameCannotUseReplacementAccess() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { _ in
            XCTFail("Old confirmation saved using replacement access")
        }

        host.access.access.lock(reason: .background)
        try host.access.unlock()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(host.access.access.validateCurrentAccess())
        XCTAssertFalse(host.controller.validateCurrentAccess())
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testRenameAllowsAReadableWalletInACorruptCatalog() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        let saved = expectation(description: "Readable wallet name saved")
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { _ in saved.fulfill() }
        await fulfillment(of: [saved], timeout: 3)
        XCTAssertFalse(host.controller.presentation.showsNameFailure)
        XCTAssertNil(host.controller.presentedViewController)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertFalse(try XCTUnwrap(host.controller.navigationItem.rightBarButtonItems?.first).isEnabled)
        XCTAssertFalse(host.controller.tableView(host.controller.tableView, canEditRowAt: IndexPath(row: 0, section: 0)))
    }

    func testRenameConfirmationRechecksOnlyTheSelectedLabelTarget() async throws {
        for renamingAccount in [false, true] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            let account = try XCTUnwrap(wallet.accounts.first)
            let data = try XCTUnwrap(host.reader.walletData[wallet.id])
            var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            changed["address"] = String(repeating: "0", count: 40)
            host.reader.walletData[wallet.id] = try JSONSerialization.data(withJSONObject: changed)
            await assertWalletReload(host.manager)

            var saved = false
            host.controller.confirmRename(wallet, account: renamingAccount ? account : nil, from: nil, to: "Savings") { _ in
                saved = true
            }
            await expectEventually { saved || host.controller.presentation.showsNameFailure }
            XCTAssertEqual(saved, !renamingAccount)
            XCTAssertEqual(host.controller.presentation.showsNameFailure, renamingAccount)
        }
    }

    func testPendingNameSaveLeavesWalletActionsAvailableAndCancelsOnLock() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        let gate = TestGate<Void>()
        defer { gate.resolve(()); host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let entered = expectation(description: "Name save started")
        let finished = expectation(description: "Name save cancelled")
        var saved = false
        host.controller.confirmRename(wallet, from: nil, to: "Savings") { _ in
            defer { finished.fulfill() }
            entered.fulfill()
            await gate.wait()
            try Task.checkCancellation()
            saved = true
        }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(host.controller.view.isUserInteractionEnabled)
        XCTAssertTrue(try XCTUnwrap(host.controller.navigationItem.rightBarButtonItems?.first).isEnabled)
        host.controller.confirmRename(wallet, from: nil, to: "Daily") { _ in XCTFail("Started a duplicate name write") }
        host.access.access.lock(reason: .background)
        gate.resolve(())
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertFalse(saved)
    }

#if os(iOS)
    func testPendingRenameFinishesWhileCoveredAndReportsFailureOnReturn() async throws {
        for (shouldFail, inactiveOnReturn) in [(false, false), (true, false), (true, true)] {
            let notifications = NotificationCenter()
            let host = try await MobileWalletOperationHost(sceneNotifications: notifications)
            addTeardownBlock { @MainActor in try await host.tearDown() }
            let scene = try XCTUnwrap(host.controller.view.window?.windowScene)
            let gate = TestGate<Void>()
            defer { gate.resolve(()); host.close() }
            let entered = expectation(description: "Name save started")
            let finished = expectation(description: "Name save finished")
            var saved = false
            host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: nil, to: "Savings") { _ in
                defer { finished.fulfill() }
                entered.fulfill()
                await gate.wait()
                try Task.checkCancellation()
                if shouldFail { throw WalletCredentialError.failedToSave(errSecInteractionNotAllowed) }
                saved = true
            }
            await fulfillment(of: [entered], timeout: 3)

            let sheet = UINavigationController(rootViewController: UIViewController())
            sheet.modalPresentationStyle = .fullScreen
            let presented = expectation(description: "Accounts list covered")
            host.controller.present(sheet, animated: false) { presented.fulfill() }
            await fulfillment(of: [presented], timeout: 3)
            XCTAssertNil(host.controller.view.window)
            gate.resolve(())
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(saved, !shouldFail)
            XCTAssertFalse(host.controller.presentation.showsNameFailure)

            if inactiveOnReturn {
                host.controller.sceneActivationState = { _ in .foregroundInactive }
                notifications.post(name: UIScene.willDeactivateNotification, object: scene)
            }
            let dismissed = expectation(description: "Accounts list visible")
            sheet.dismiss(animated: false) { dismissed.fulfill() }
            await fulfillment(of: [dismissed], timeout: 3)
            if inactiveOnReturn {
                XCTAssertFalse(host.controller.presentation.showsNameFailure)
                host.controller.sceneActivationState = { _ in .foregroundActive }
                notifications.post(name: UIScene.didActivateNotification, object: nil)
                XCTAssertFalse(host.controller.presentation.showsNameFailure)
                notifications.post(name: UIScene.didActivateNotification, object: scene)
                await expectEventually { host.controller.presentation.showsNameFailure }
            }
            XCTAssertEqual(host.controller.presentation.showsNameFailure, shouldFail)
            host.controller.presentation.showsNameFailure = false
            notifications.post(name: UIScene.didActivateNotification, object: scene)
            XCTAssertFalse(host.controller.presentation.showsNameFailure)
        }
    }
#endif

    func testRenameFailureIsInlineAndReleasesNameActionsWithoutWaitingForAnOpenSheet() async throws {
        for lock in [false, true] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            let gate = TestGate<Void>()
            defer { gate.resolve(()); host.close() }
            let entered = expectation(description: "Name save started")
            let failed = expectation(description: "Name save failed")
            host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: nil, to: "Savings") { _ in
                entered.fulfill()
                await gate.wait()
                failed.fulfill()
                throw WalletCredentialError.failedToRead(errSecInteractionNotAllowed)
            }
            await fulfillment(of: [entered], timeout: 3)
            host.controller.tableView(host.controller.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
            let sheet = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
            await expectEventually { !sheet.isBeingPresented }
            if lock { host.access.access.lock(reason: .background) }
            gate.resolve(())
            await fulfillment(of: [failed], timeout: 3)
            if lock {
                await expectEventually { host.controller.presentedViewController == nil }
                XCTAssertFalse(host.controller.presentation.showsNameFailure)
                XCTAssertNil(host.controller.presentedViewController)
            } else {
                await expectEventually { host.controller.presentation.showsNameFailure }
                XCTAssertTrue(host.controller.presentedViewController === sheet)
                XCTAssertNil(sheet.presentedViewController)
                let rename = try XCTUnwrap(sheet.actions.first { $0.title == Strings.setName || $0.title == Strings.editName })
                XCTAssertTrue(rename.isEnabled)
                await withCheckedContinuation { continuation in
                    sheet.dismissAfterCurrentTransition(animated: true) { continuation.resume() }
                }
                XCTAssertNil(host.controller.presentedViewController)
                XCTAssertTrue(host.controller.presentation.showsNameFailure)
                let saved = expectation(description: "A new rename can start after failure")
                host.controller.confirmRename(try XCTUnwrap(host.manager.wallets.first), from: nil, to: "Daily") { _ in saved.fulfill() }
                await fulfillment(of: [saved], timeout: 3)
                XCTAssertFalse(host.controller.presentation.showsNameFailure)
            }
        }
    }

    func testHealthyRefreshPreservesAnAlreadyRevealedSecret() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let alert = try XCTUnwrap(host.controller.secretPresentation.alert)
        host.inventory.holdNextRead()
        let refresh = Task { await host.manager.reloadFromStore() }
        defer { refresh.cancel(); host.inventory.release() }
        await fulfillment(of: [host.inventory.entered], timeout: 3)
        XCTAssertTrue(host.didPerform(.export))
        XCTAssertTrue(host.controller.secretPresentation.alert === alert)
        host.inventory.release()
        let loaded = await refresh.value
        XCTAssertTrue(loaded)
        await expectEventually { host.didPerform(.export) }
        XCTAssertTrue(host.controller.secretPresentation.alert === alert)
    }

    func testLastAccountRemovalShowsBothWarningsBeforeAuthentication() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        var authentications = 0
        host.controller.authenticate = { _, _, _, _ in authentications += 1; return nil }
        host.controller.tableView(host.controller.tableView, commit: .delete, forRowAt: IndexPath(row: 0, section: 0))
        let alert = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, Strings.removingTheLastAccount)
        XCTAssertEqual(alert.message, Strings.removedWalletsCantBeRecovered)
        XCTAssertEqual(alert.actions.map(\.title), [Strings.cancel, Strings.removeAnyway])
        XCTAssertEqual(authentications, 0)
        host.controller.dismiss(animated: false)
        XCTAssertFalse(host.didPerform(.delete))
    }

    func testBackgroundingOneSceneDismissesRemovalWarningWhileWalletStaysUnlocked() async throws {
        let notifications = NotificationCenter()
        let host = try await MobileWalletOperationHost(sceneNotifications: notifications)
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let controller = host.controller
        let scene = try XCTUnwrap(controller.view.window?.windowScene)
        let session = try host.access.access.requireCurrentAccess()
        controller.authenticate = { _, _, _, _ in
            XCTFail("Dismissing a removal warning must not start authentication")
            return nil
        }
        let index = IndexPath(row: 0, section: 0)
        controller.tableView(controller.tableView, commit: .delete, forRowAt: index)
        let warning = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(warning.actions.last?.title, Strings.removeAnyway)
        await expectEventually { warning.viewIfLoaded?.window != nil && !warning.isBeingPresented }

        controller.sceneActivationState = { _ in .background }
        notifications.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        await expectEventually { controller.presentedViewController == nil && warning.viewIfLoaded?.window == nil }
        controller.sceneActivationState = { _ in .foregroundActive }
        notifications.post(name: UIScene.didActivateNotification, object: scene)
        XCTAssertTrue(host.access.access.session === session)
        XCTAssertFalse(host.didPerform(.delete))

        controller.tableView(controller.tableView, commit: .delete, forRowAt: index)
        let fresh = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertFalse(fresh === warning)
        XCTAssertEqual(fresh.title, Strings.removingTheLastAccount)
        XCTAssertEqual(fresh.actions.last?.title, Strings.removeAnyway)
        await expectEventually { fresh.viewIfLoaded?.window != nil && !fresh.isBeingPresented }
    }

    func testRemovedWalletClearsAnAlreadyRevealedSecret() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        try await host.begin(.export)
        host.authentication.complete()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let alert = try XCTUnwrap(host.controller.secretPresentation.alert)
        let inventoryReads = host.inventory.reads
        host.reader.attributes = []
        host.reader.walletData = [:]

        await assertWalletReload(host.manager)

        await expectEventually { host.controller.secretPresentation.alert == nil }
        XCTAssertNil(alert.message)
        XCTAssertEqual(host.inventory.reads, inventoryReads + 1)
    }

    func testSuccessfulAuthenticationWaitsForTheOriginalSceneToActivate() async throws {
        for operation in MobileWalletOperationHost.Operation.allCases {
            let host = try await MobileWalletOperationHost(sceneNotifications: NotificationCenter())
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let scene = try await host.authenticateWhileInactive(operation)

            host.controller.sceneActivationState = { $0.activationState }
            host.controller.sceneNotifications.post(name: UIScene.didActivateNotification, object: scene)

            await expectEventually(timeout: 5) { host.didPerform(operation) }
        }
    }

    func testSceneExitOrLockCancelsTheWaitForActivation() async throws {
        let exits: [Notification.Name?] = [UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification, nil]
        for operation in MobileWalletOperationHost.Operation.allCases {
            for exit in exits {
                let host = try await MobileWalletOperationHost(sceneNotifications: NotificationCenter())
                addTeardownBlock { @MainActor in try await host.tearDown() }
                defer { host.close() }
                weak var grant: WalletAuthenticationGrant?
                host.controller.authenticate = { [authentication = host.authentication] _, _, _, challenge in
                    let result = await authentication.run(challenge)
                    grant = result
                    return result
                }
                let scene = try await host.authenticateWhileInactive(operation)
                XCTAssertNotNil(grant)

                if let exit {
                    host.controller.sceneNotifications.post(name: exit, object: scene)
                } else {
                    host.access.access.lock(reason: .idle)
                }
                await expectEventually { grant == nil }
                host.controller.sceneActivationState = { $0.activationState }
                host.controller.sceneNotifications.post(name: UIScene.didActivateNotification, object: scene)
                XCTAssertFalse(host.didPerform(operation))
                XCTAssertEqual(host.manager.wallets.count, 1)
            }
        }
    }

    func testPendingAuthenticationSurvivesSharedWalletReload() async throws {
        for operation in MobileWalletOperationHost.Operation.allCases {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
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

    func testSuccessfulAuthenticationWaitsForSharedReloadBeforeExportOrDelete() async throws {
        for operation in MobileWalletOperationHost.Operation.allCases {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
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
            XCTAssertEqual(host.inventory.reads, 2)
            XCTAssertEqual(host.authentication.cancellations, 0)

            host.inventory.release()
            let loaded = await reload.value
            XCTAssertTrue(loaded)
            await expectEventually(timeout: 5) { host.didPerform(operation) }
            XCTAssertEqual(host.authentication.cancellations, 0)
            XCTAssertEqual(host.inventory.reads, operation == .delete ? 3 : 2)
        }
    }

    func testFailedSharedReloadOrLockCancelsAuthenticationBeforeExportOrDelete() async throws {
        for operation in MobileWalletOperationHost.Operation.allCases {
            for lock in [false, true] {
                let host = try await MobileWalletOperationHost()
                addTeardownBlock { @MainActor in try await host.tearDown() }
                defer { host.close() }
                try await host.begin(operation)
                host.inventory.holdNextRead()
                if !lock { host.reader.attributesStatus = errSecInteractionNotAllowed }
                let reload = Task { await host.manager.reloadFromStore() }
                defer { reload.cancel(); host.inventory.release() }
                await fulfillment(of: [host.inventory.entered], timeout: 3)
                if lock { host.access.access.lock(reason: .background) }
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

    func testWalletListInitialFailureStaysDistinctFromAnEmptyWallet() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        controller.walletsManager = manager
        controller.loadViewIfNeeded()

        XCTAssertEqual(controller.presentation.state, .failedToLoad)
        XCTAssertEqual(controller.tableView.numberOfSections, 0)
        XCTAssertEqual(controller.navigationItem.rightBarButtonItems?.compactMap(\.accessibilityLabel), [Strings.addWallet, Strings.bigWallet])
        XCTAssertFalse(controller.navigationItem.rightBarButtonItems?.first?.isEnabled ?? true)

        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.presentation.state == .noData }

        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.first?.isEnabled == true)
    }

    func testWalletListFailedRefreshKeepsPublicRowsAndFencesEditing() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        let ids = (0..<24).map { "cached-wallet-\($0)" }
        reader.attributes = ids.map { reader.walletAttributes(id: $0) }
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        reader.walletData = Dictionary(uniqueKeysWithValues: ids.map { ($0, WalletCoreProxyTestVectors.ownedMnemonicWalletJSON) })
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let controller = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        controller.walletsManager = manager
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        controller.view.layoutIfNeeded()
        let sections = controller.tableView.numberOfSections
        let rows = controller.tableView.numberOfRows(inSection: 0)
        let lastRow = IndexPath(row: 0, section: sections - 1)
        controller.tableView.scrollToRow(at: lastRow, at: .bottom, animated: false)
        XCTAssertGreaterThan(controller.tableView.contentOffset.y, controller.tableView.bounds.height)

        reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(manager, succeeds: false)

        XCTAssertEqual(controller.presentation.state, .hasData)
        XCTAssertEqual(controller.tableView.numberOfSections, sections)
        XCTAssertEqual(controller.tableView.numberOfRows(inSection: 0), rows)
        controller.view.layoutIfNeeded()
        let headerFrame = try XCTUnwrap(controller.tableView.tableHeaderView).frame
        XCTAssertTrue(controller.tableView.bounds.intersects(headerFrame))
        XCTAssertTrue(controller.presentation.status?.showsRetry == true)
        XCTAssertFalse(controller.tableView(controller.tableView, canEditRowAt: IndexPath(row: 0, section: 0)))
        let header = try XCTUnwrap(controller.tableView(controller.tableView, viewForHeaderInSection: 0) as? AccountsHeaderView)
        XCTAssertFalse(header.canEdit)
        XCTAssertTrue(controller.presentation.status?.canRetry == true)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)

        controller.tableView.scrollToRow(at: lastRow, at: .bottom, animated: false)
        let offset = controller.tableView.contentOffset
        NotificationCenter.default.post(name: Notification.Name("walletsChanged"), object: nil)
        XCTAssertEqual(controller.tableView.contentOffset, offset)

        reader.attributesStatus = errSecSuccess
        controller.retryWalletLoad()
        await expectEventually { manager.isStoreReady && controller.presentation.status?.showsRetry != true }
        XCTAssertTrue(controller.tableView(controller.tableView, canEditRowAt: IndexPath(row: 0, section: 0)))
        let refreshedHeader = try XCTUnwrap(controller.tableView(controller.tableView, viewForHeaderInSection: 0) as? AccountsHeaderView)
        XCTAssertTrue(refreshedHeader.canEdit)
    }

    func testCorruptRefreshRemovesPublicRowsAndRejectsRetainedCopyThroughRetry() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let data = try XCTUnwrap(host.reader.walletData[wallet.id])
        let copyAddress = { host.controller.copyAddress(account, wallet: wallet) }

        host.reader.attributesStatus = errSecInteractionNotAllowed
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertEqual(host.controller.tableView.numberOfSections, 1)
        let beforeCopy = UIPasteboard.general.changeCount
        copyAddress()
        XCTAssertGreaterThan(UIPasteboard.general.changeCount, beforeCopy)
        XCTAssertEqual(UIPasteboard.general.string, account.address)
        let copied = UIPasteboard.general.changeCount

        host.reader.attributesStatus = errSecSuccess
        host.reader.walletData[wallet.id] = Data("invalid".utf8)
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertEqual(host.manager.loadState, .failed(.corrupt))
        XCTAssertEqual(host.controller.presentation.state, .failedToLoad)
        XCTAssertEqual(host.controller.tableView.numberOfSections, 0)
        copyAddress()
        XCTAssertEqual(UIPasteboard.general.changeCount, copied)

        host.reader.attributesStatus = errSecInteractionNotAllowed
        host.inventory.holdNextRead()
        host.controller.retryWalletLoad()
        await fulfillment(of: [host.inventory.entered], timeout: 3)
        XCTAssertEqual(host.manager.loadState, .loading)
        XCTAssertEqual(host.controller.tableView.numberOfSections, 0)
        copyAddress()
        XCTAssertEqual(UIPasteboard.general.changeCount, copied)
        host.inventory.release()
        await expectEventually {
            host.manager.loadState == .failed(.unavailable) && host.controller.presentation.state == .failedToLoad && host.controller.presentation.canRetryLoad
        }
        XCTAssertEqual(host.controller.tableView.numberOfSections, 0)
        copyAddress()
        XCTAssertEqual(UIPasteboard.general.changeCount, copied)

        host.reader.attributesStatus = errSecSuccess
        host.reader.walletData[wallet.id] = data
        host.controller.retryWalletLoad()
        await expectEventually { host.manager.isStoreReady && host.controller.tableView.numberOfSections == 1 }
        copyAddress()
        XCTAssertGreaterThan(UIPasteboard.general.changeCount, copied)
    }

    func testLockedWalletListIgnoresRetainedRetryActions() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        controller.walletsManager = manager
        controller.loadViewIfNeeded()
        fixture.access.lock(reason: .background)
        reader.attributesStatus = errSecSuccess

        controller.retryWalletLoad()
        await Task.yield()

        XCTAssertEqual(manager.loadState, .failed(.unavailable))
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
    }

    func testUnavailableCredentialOffersRetryAndBackupWithoutCopyOrRemoval() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let password = host.reader.passwordData
        let row = IndexPath(row: 0, section: 0)
        host.controller.tableView(host.controller.tableView, didSelectRowAt: row)
        let sheet = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(sheet.message, account.address)
        XCTAssertTrue(sheet.actions.contains { $0.title == Strings.copyAddress })

        host.reader.passwordData = nil
        await assertWalletReload(host.manager)
        await expectEventually { host.controller.presentedViewController == nil }
        XCTAssertFalse(host.manager.isWalletUnreadable(wallet))
        XCTAssertFalse(host.manager.canEdit(wallet))
        XCTAssertFalse(host.manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertEqual(host.controller.presentation.status?.showsRetry, true)
        host.controller.tableView(host.controller.tableView, didSelectRowAt: row)
        let alert = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        XCTAssertNil(alert.message)
        XCTAssertFalse(alert.actions.contains { $0.title == Strings.copyAddress })
        XCTAssertTrue(alert.actions.contains { $0.title == Strings.showPrivateKey && $0.isEnabled })
        host.reader.passwordData = password
        await host.manager.retryWalletLoad()
        XCTAssertTrue(host.manager.canUsePublicAccount(account, wallet: wallet))
        await expectEventually { host.controller.presentedViewController == nil }
    }

    private func walletExceedingAutomaticVerificationLimit(isMnemonic: Bool = false) throws -> Data {
        let fixture = WalletCoreProxyTestVectors.walletCoreJSONVariantPrivateKeyFixtures[0].json
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var crypto = try XCTUnwrap(object["crypto"] as? [String: Any])
        var parameters = try XCTUnwrap(crypto["kdfparams"] as? [String: Any])
        parameters["c"] = WalletImportLimits.maximumPBKDF2Work + 1
        crypto["kdfparams"] = parameters
        object["crypto"] = crypto
        if isMnemonic {
            object["type"] = "mnemonic"
            let addresses = [WalletCoreProxyTestVectors.multiAccountEthereumAddress, WalletCoreProxyTestVectors.oneEthereumAddress]
            object["address"] = addresses[0]
            object["activeAccounts"] = addresses.enumerated().map { index, address in
                ["address": address, "coin": WalletCoin.ethereum.rawValue,
                 "derivationPath": "m/44'/60'/0'/0/\(index)"] as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testOverlappingMenuRequestsKeepTheVisibleAccountSheetBoundToStoreUpdates() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let controller = host.controller
        let table = controller.tableView
        table.layoutIfNeeded()
        let header = try XCTUnwrap(table.headerView(forSection: 0) as? AccountsHeaderView)
        let row = IndexPath(row: 0, section: 0)
        controller.tableView(table, didSelectRowAt: row)
        let sheet = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(sheet.message, try XCTUnwrap(host.manager.wallets.first?.accounts.first).address)
        controller.tableView(table, didSelectRowAt: row)
        try XCTUnwrap(header.editWallet)()
        XCTAssertTrue(controller.presentedViewController === sheet)
        await expectEventually { !sheet.isBeingPresented }

        host.reader.attributesStatus = errSecInteractionNotAllowed
        await host.manager.handleExternalWalletStoreChange().value
        await expectEventually { controller.presentedViewController == nil }
    }

    func testRetainedHeaderActionCannotOpenAReplacementWalletAtTheSameIndex() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let controller = host.controller
        let table = controller.tableView
        table.layoutIfNeeded()
        let original = try XCTUnwrap(table.headerView(forSection: 0) as? AccountsHeaderView)
        let editOriginal = try XCTUnwrap(original.editWallet)
        let replacement = "replacement-wallet"
        host.reader.attributes = [host.reader.walletAttributes(id: replacement)]
        host.reader.walletData = [replacement: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        await assertWalletReload(host.manager)
        table.layoutIfNeeded()
        let current = try XCTUnwrap(table.headerView(forSection: 0) as? AccountsHeaderView)
        XCTAssertEqual(host.manager.walletsForDisplay.first?.id, replacement)
        editOriginal()
        XCTAssertNil(controller.presentedViewController)
        try XCTUnwrap(current.editWallet)()
        XCTAssertTrue(controller.presentedViewController is UIAlertController)
    }

    func testWalletHeaderSheetDismissesWhenVerificationLimitWarningChanges() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        let password = host.reader.passwordData
        host.reader.walletData[id] = try walletExceedingAutomaticVerificationLimit(isMnemonic: true)
        await assertWalletReload(host.manager)
        let wallet = try XCTUnwrap(host.manager.currentWallet(id: id))
        let controller = host.controller
        let table = try XCTUnwrap(controller.tableView)
        func showHeaderSheet() throws -> UIAlertController {
            table.layoutIfNeeded()
            let header = try XCTUnwrap(table.headerView(forSection: 0) as? AccountsHeaderView)
            try XCTUnwrap(header.editWallet)()
            return try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        }

        let warning = try showHeaderSheet()
        let guidance = String(format: Strings.walletVerificationLimitFormat, Strings.showSecretWords)
        XCTAssertEqual(warning.message, guidance)
        XCTAssertEqual(controller.presentation.status?.message, guidance)
        host.reader.passwordData = nil
        await assertWalletReload(host.manager)
        XCTAssertTrue(host.manager.needsWalletCheck(wallet))
        await expectEventually { controller.presentedViewController == nil }

        let unchecked = try showHeaderSheet()
        XCTAssertNil(unchecked.message)
        host.reader.passwordData = password
        await assertWalletReload(host.manager)
        XCTAssertTrue(host.manager.exceedsAutomaticVerificationLimit(wallet))
        await expectEventually { controller.presentedViewController == nil }
    }

    func testVerificationLimitOffersOnlyBackupWhileRecoveringFromACorruptSibling() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        let attributes = host.reader.attributes
        host.reader.walletData[id] = try walletExceedingAutomaticVerificationLimit(isMnemonic: true)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)

        let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertTrue(host.manager.offersWalletRecovery)
        XCTAssertTrue(host.manager.exceedsAutomaticVerificationLimit(wallet))
        XCTAssertEqual(wallet.accounts.count, 2)
        let controller = host.controller
        let add = try XCTUnwrap(controller.navigationItem.rightBarButtonItems?.first)
        XCTAssertFalse(add.isEnabled)
        let table = try XCTUnwrap(controller.tableView)
        table.layoutIfNeeded()
        let header = try XCTUnwrap(table.headerView(forSection: 0) as? AccountsHeaderView)
        try XCTUnwrap(header.editWallet)()
        let headerSheet = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(headerSheet.message, Strings.walletRecoveryAvailable)
        XCTAssertTrue(headerSheet.actions.contains { $0.title == Strings.showSecretWords && $0.isEnabled })
        await expectEventually { !headerSheet.isBeingPresented }
        controller.dismiss(animated: false)
        await expectEventually { controller.presentedViewController == nil }

        let row = IndexPath(row: 0, section: 0)
        controller.tableView(table, didSelectRowAt: row)
        let accountSheet = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(accountSheet.message, Strings.walletRecoveryAvailable)
        XCTAssertTrue(accountSheet.actions.contains { $0.title == Strings.showPrivateKey && $0.isEnabled })
        await expectEventually { !accountSheet.isBeingPresented }

        host.reader.attributes = attributes
        host.reader.walletData["broken"] = nil
        await assertWalletReload(host.manager)
        await expectEventually { controller.presentedViewController == nil }
        XCTAssertTrue(add.isEnabled)
        table.layoutIfNeeded()
        controller.tableView(table, didSelectRowAt: row)
        let restored = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertTrue(restored.actions.contains { $0.title == Strings.showSecretWords && $0.isEnabled })
        XCTAssertTrue(restored.actions.contains { $0.title == Strings.showPrivateKey && $0.isEnabled })
        XCTAssertEqual(restored.message, String(format: Strings.walletVerificationLimitFormat, Strings.showSecretWords))
    }

    func testAutomaticVerificationLimitOffersBackupInsteadOfRetry() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        let stored = try walletExceedingAutomaticVerificationLimit()
        host.reader.walletData[id] = stored
        await assertWalletReload(host.manager)

        let wallet = try XCTUnwrap(host.manager.currentWallet(id: id))
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertTrue(host.manager.exceedsAutomaticVerificationLimit(wallet))
        XCTAssertFalse(host.manager.needsWalletCheck(wallet))
        XCTAssertFalse(host.manager.isWalletUnreadable(wallet))
        XCTAssertFalse(host.manager.canUsePublicAccount(account, wallet: wallet))
        XCTAssertFalse(host.manager.canEdit(wallet))
        XCTAssertTrue(host.manager.canExport(wallet))
        let controller = host.controller
        XCTAssertNotNil(controller.presentation.status)
        let guidance = String(format: Strings.walletVerificationLimitFormat, Strings.showPrivateKey)
        XCTAssertEqual(controller.presentation.status?.message, guidance)
        XCTAssertFalse(controller.presentation.status?.showsRetry == true)
        XCTAssertFalse(controller.presentation.status?.showsProgress == true)
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.first?.isEnabled == true)
        let table = try XCTUnwrap(controller.tableView)
        let row = IndexPath(row: 0, section: 0)
        XCTAssertFalse(controller.tableView(table, canEditRowAt: row))
        table.layoutIfNeeded()
        controller.tableView(table, didSelectRowAt: row)
        let sheet = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(sheet.message, guidance)
        XCTAssertFalse(sheet.actions.contains { $0.title == Strings.copyAddress })
        XCTAssertTrue(sheet.actions.contains { $0.title == Strings.showPrivateKey && $0.isEnabled })
        XCTAssertFalse(sheet.actions.contains { $0.title == Strings.removeWallet && $0.isEnabled })

        host.reader.attributes.append(host.reader.walletAttributes(id: "sibling"))
        host.reader.walletData["sibling"] = try walletExceedingAutomaticVerificationLimit(isMnemonic: true)
        await assertWalletReload(host.manager)
        XCTAssertEqual(controller.presentation.status?.message, Strings.walletVerificationLimitSummary)
        XCTAssertFalse(controller.presentation.status?.showsRetry == true)

        host.reader.walletData["sibling"] = WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture
        await assertWalletReload(host.manager)
        XCTAssertTrue(controller.presentation.status?.showsRetry == true)
        XCTAssertEqual(controller.presentation.status?.message, Strings.walletUnlockRecovery)
        XCTAssertEqual(host.reader.walletData[id], stored)
    }

    func testUndecryptableWalletOffersBackupImportWithoutAddressOrDeletionActions() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let suite = "UndecryptableWallet.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let keys = MobileWalletOperationVaultKeys()
        let vault = SafariApprovalVault(fileURL: directory.appendingPathComponent("vault"), keyStore: keys)
        let publisher = SafariApprovalVaultHost(vault: vault, defaults: defaults, integrityKeyStore: keys,
            notificationCenter: NotificationCenter(), sourceSnapshot: host.manager.makeSafariApprovalSourceReader())
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let source = try XCTUnwrap(host.reader.walletData[wallet.id])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: source) as? [String: Any])
        var crypto = try XCTUnwrap(object["crypto"] as? [String: Any])
        crypto["mac"] = String(repeating: "00", count: 32)
        object["crypto"] = crypto
        let damaged = try JSONSerialization.data(withJSONObject: object)
        host.reader.walletData[wallet.id] = damaged
        host.manager.approvalVaultHost = publisher
        await assertWalletReload(host.manager)
        let account = try XCTUnwrap(wallet.accounts.first)
        XCTAssertFalse(host.manager.canUsePublicAccount(account, wallet: wallet))
        let copyCount = UIPasteboard.general.changeCount
        host.controller.copyAddress(account, wallet: wallet)
        XCTAssertEqual(UIPasteboard.general.changeCount, copyCount)
        await publisher.start(backgroundTask: { _ in {} }, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
        await publisher.waitForReconciliation()
        let controller = host.controller
        let table = try XCTUnwrap(controller.tableView)
        let row = IndexPath(row: 0, section: 0)
        await expectEventually { controller.presentation.status?.showsRetry == true }
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.first?.isEnabled == true)
        XCTAssertFalse(controller.tableView(table, canEditRowAt: row))
        XCTAssertTrue(try XCTUnwrap(vault.reviewCatalog()).orderedAccounts.isEmpty)
        controller.tableView(table, didSelectRowAt: row)
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.message, Strings.walletUnlockRecovery)
        XCTAssertEqual(alert.actions.map(\.title), [Strings.importWallet, Strings.cancel])
        XCTAssertEqual(host.reader.walletData[wallet.id], damaged)

        await expectEventually { !alert.isBeingPresented }
        controller.dismiss(animated: false)
        await expectEventually { controller.presentedViewController == nil }
        host.reader.walletData[wallet.id] = source
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await host.manager.retryWalletLoad()
        XCTAssertTrue(host.manager.offersWalletRecovery)
        XCTAssertFalse(host.manager.isWalletUnreadable(wallet))
        controller.tableView(table, didSelectRowAt: row)
        let actions = try XCTUnwrap(controller.presentedViewController as? UIAlertController).actions
        XCTAssertTrue(actions.contains { $0.title == Strings.showSecretWords && $0.isEnabled })
        XCTAssertTrue(actions.contains { $0.title == Strings.showPrivateKey && $0.isEnabled })
    }

    func testColdCorruptStoreListsHealthyWalletForBackupWithEditingDisabled() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let reader = KeychainCopyMatchingStub()
        reader.attributes = ["broken", "healthy"].map { reader.walletAttributes(id: $0) }
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        reader.walletData = ["broken": Data(), "healthy": WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        let inventory = HeldMobileWalletInventory()
        let manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            inventory.waitIfHeld()
            return reader.copyMatching(query, result)
        }))
        await assertWalletReload(manager, succeeds: false)
        let controller = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        controller.walletsManager = manager
        controller.loadViewIfNeeded()

        XCTAssertEqual(controller.presentation.state, .hasData)
        XCTAssertEqual(controller.tableView.numberOfSections, 1)
        XCTAssertEqual(controller.tableView.numberOfRows(inSection: 0), 1)
        let header = try XCTUnwrap(controller.tableView(controller.tableView, viewForHeaderInSection: 0) as? AccountsHeaderView)
        XCTAssertTrue(header.canEdit)
        XCTAssertFalse(controller.tableView(controller.tableView, canEditRowAt: IndexPath(row: 0, section: 0)))
        XCTAssertFalse(try XCTUnwrap(controller.navigationItem.rightBarButtonItems?.first).isEnabled)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let host = MobileTestWindowHost()
        window.rootViewController = host
        let navigation = controller.inNavigationController
        navigation.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        host.embed(navigation, frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        guard await expectEventually({ host.appeared }) else { return }
        window.layoutIfNeeded()
        let area = host.view.safeAreaLayoutGuide.layoutFrame
        navigation.view.frame = CGRect(origin: area.origin, size: CGSize(width: min(375, area.width), height: min(667, area.height)))
        navigation.view.layoutIfNeeded()

        let greek = try XCTUnwrap(Bundle.main.url(forResource: "el", withExtension: "lproj").flatMap(Bundle.init(url:)))
        let message = greek.localizedString(forKey: "Some wallets could not be loaded. Try backing up the wallets shown.", value: nil, table: nil)
        let retryTitle = greek.localizedString(forKey: "Try Again", value: nil, table: nil)
        let status = WalletListStatus(message: message, showsRetry: true, canRetry: true, retryTitle: retryTitle)
        controller.tableView.installWalletTitle(Strings.wallets, status: status) { [weak controller] in controller?.retryWalletLoad() }
        controller.view.layoutIfNeeded()
        controller.tableView.layoutIfNeeded()
        let banner = try XCTUnwrap(controller.tableView.tableHeaderView)
        let measured = UIHostingController(rootView: WalletStatusBanner(status: status, retry: {}).dynamicTypeSize(.accessibility5))
        let size = measured.sizeThatFits(in: CGSize(width: banner.bounds.width, height: .greatestFiniteMagnitude))
        XCTAssertGreaterThan(size.height, 100)
        XCTAssertGreaterThanOrEqual(banner.bounds.height + 1, size.height)
        let labelFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: navigation.traitCollection)
        let textHeight = (message as NSString).boundingRect(
            with: CGSize(width: banner.bounds.width - 24, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: labelFont], context: nil).height
        XCTAssertGreaterThanOrEqual(size.height + 2, textHeight + 44)

        func assertHittable(_ target: UIView, line: UInt = #line) {
            let point = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: window)
            let hit = window.hitTest(point, with: nil)
            XCTAssertTrue(hit === target || hit?.isDescendant(of: target) == true, line: line)
        }
        let table = try XCTUnwrap(controller.tableView)
        let row = IndexPath(row: 0, section: 0)
        table.scrollToRow(at: row, at: .middle, animated: false)
        table.layoutIfNeeded()
        assertHittable(try XCTUnwrap(table.cellForRow(at: row)))
        let retryRect = CGRect(x: banner.frame.minX, y: banner.frame.maxY - 52, width: banner.frame.width, height: 44)
        table.scrollRectToVisible(retryRect.insetBy(dx: 0, dy: -navigation.navigationBar.bounds.height), animated: false)
        table.layoutIfNeeded()
        let point = table.convert(CGPoint(x: retryRect.midX, y: retryRect.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(point, with: nil))
        XCTAssertTrue(hit === banner || hit.isDescendant(of: banner))

        inventory.holdNextRead()
        defer { inventory.release() }
        controller.retryWalletLoad()
        await fulfillment(of: [inventory.entered], timeout: 3)
        XCTAssertTrue(controller.presentation.status?.showsProgress == true)
        XCTAssertFalse(controller.presentation.status?.canRetry == true)
        XCTAssertTrue(header.canEdit)
        inventory.release()
        await expectEventually { controller.presentation.status?.canRetry == true && controller.presentation.status?.showsProgress == false }
    }

    func testOpenAccountSheetDisablesExportsWhenItsWalletChanges() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let table = try XCTUnwrap(host.controller.tableView)
        table.layoutIfNeeded()
        host.controller.tableView(table, didSelectRowAt: IndexPath(row: 0, section: 0))
        let sheet = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        let exports = sheet.actions.filter { $0.title == Strings.showPrivateKey || $0.title == Strings.showSecretWords }
        XCTAssertEqual(exports.count, 2)
        XCTAssertTrue(exports.allSatisfy(\.isEnabled))

        host.reader.attributes.append(host.reader.walletAttributes(id: "sibling"))
        host.reader.walletData["sibling"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(exports.allSatisfy(\.isEnabled))

        host.reader.walletData["sibling"] = WalletCoreProxyTestVectors.ownedMnemonicWalletJSON
        host.reader.walletData[wallet.id] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        XCTAssertTrue(host.manager.canExportWallets)
        XCTAssertTrue(exports.allSatisfy { !$0.isEnabled })

        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: WalletCoreProxyTestVectors.walletCoreJSONMnemonicFixture) as? [String: Any])
        changed["address"] = String(repeating: "0", count: 40)
        host.reader.walletData[wallet.id] = try JSONSerialization.data(withJSONObject: changed)
        await assertWalletReload(host.manager)
        XCTAssertTrue(exports.allSatisfy { !$0.isEnabled })
    }

    func testAccountlessRecoveryReplacementRequiresReopeningTheBackupWarning() async throws {
        let records = try accountlessRecoveryWalletRecords()
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        host.reader.walletData[id] = records.original
        await assertWalletReload(host.manager, succeeds: false)
        let original = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertTrue(original.accounts.isEmpty)
        let controller = host.controller
        controller.didTapExportWallet(original, specificAccount: nil)
        let warning = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        let confirmation = try XCTUnwrap(warning.actions.first { $0.title == Strings.iUnderstandTheRisks })
        await expectEventually { warning.viewIfLoaded?.window != nil && !warning.isBeingPresented }
        XCTAssertTrue(confirmation.isEnabled)

        host.reader.walletData[id] = records.replacement
        await assertWalletReload(host.manager, succeeds: false)

        let replacement = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertTrue(replacement.accounts.isEmpty)
        XCTAssertFalse(confirmation.isEnabled)
        controller.authenticateForExport(original, specificAccount: nil, dismissing: warning)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.presentedViewController === warning)
        warning.dismiss(animated: false)
        await expectEventually { controller.presentedViewController == nil }
        controller.didTapExportWallet(replacement, specificAccount: nil)
        let fresh = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertFalse(fresh === warning)
        XCTAssertTrue(fresh.actions.contains { $0.title == Strings.iUnderstandTheRisks && $0.isEnabled })
        await expectEventually { fresh.viewIfLoaded?.window != nil && !fresh.isBeingPresented }
        controller.authenticateForExport(replacement, specificAccount: nil, dismissing: fresh)
        await fulfillment(of: [host.authentication.entered], timeout: 3)
        host.authentication.complete()
        await expectEventually(timeout: 5) {
            guard let alert = controller.secretPresentation.alert else { return false }
            return alert.message == WalletCoreProxyTestVectors.abandonMnemonic &&
                alert.viewIfLoaded?.window != nil && !alert.isBeingPresented
        }
    }

    func testAuthenticatedBackupFailureIsReportedForTheSelectedWallet() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let id = try XCTUnwrap(host.manager.wallets.first?.id)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(host.reader.walletData[id])) as? [String: Any])
        record["address"] = String(repeating: "0", count: 40)
        host.reader.walletData[id] = try JSONSerialization.data(withJSONObject: record)
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
        host.controller.authenticateForExport(wallet, specificAccount: nil)
        await fulfillment(of: [host.authentication.entered], timeout: 3)
        host.authentication.complete()
        await expectEventually(timeout: 5) {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
        }
        XCTAssertNil(host.controller.secretPresentation.alert)
    }

    func testManualBackupBlocksCompetingSheetsFromAuthenticationThroughReveal() async throws {
        let export = HeldMobileWalletInventory()
        let host = try await MobileWalletOperationHost(prepareWalletRead: { _ in
            if !Thread.isMainThread { export.waitIfHeld() }
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { export.release(); host.close() }
        let controller = host.controller
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        try await host.begin(.export)

        func assertBusy() {
            XCTAssertFalse(controller.view.isUserInteractionEnabled)
            XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.allSatisfy { !$0.isEnabled } == true)
            _ = controller.perform(NSSelectorFromString("preferencesButtonTapped"))
            controller.didTapExportWallet(wallet, specificAccount: nil)
            controller.tableView(controller.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
            XCTAssertNil(controller.presentedViewController)
        }

        assertBusy()
        export.holdNextRead()
        host.authentication.complete()
        await fulfillment(of: [export.entered], timeout: 5)
        assertBusy()
        export.release()
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        controller.secretPresentation.invalidate()
        await expectEventually { controller.presentedViewController == nil }
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
    }

    func testCancelledManualBackupAuthenticationRestoresActions() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        host.controller.authenticate = { _, _, _, _ in nil }
        host.controller.authenticateForExport(wallet, specificAccount: nil)
        XCTAssertFalse(host.controller.view.isUserInteractionEnabled)
        await expectEventually { host.controller.view.isUserInteractionEnabled }
        XCTAssertTrue(host.controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testCopyFailureRemainsPresentableAfterTheSecretAlertAutoDismisses() async throws {
        let copy = HeldMobileWalletInventory()
        let host = try await MobileWalletOperationHost(prepareWalletRead: { _ in
            if !Thread.isMainThread { copy.waitIfHeld() }
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { copy.release(); host.close() }
        let controller = host.controller
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let token = try XCTUnwrap(controller.beginSecretPresentation())
        let challenge = try await host.manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        controller.showKey(wallet: wallet, specificAccount: nil, authorization: grant, initialBackupToken: token)
        await expectEventually(timeout: 5) { host.didPerform(.export) }
        let alert = try XCTUnwrap(controller.secretPresentation.alert)

        copy.holdNextRead()
        controller.secretPresentation.finish(token, copying: true)
        await fulfillment(of: [copy.entered], timeout: 5)
        alert.dismiss(animated: false)
        await expectEventually { controller.presentedViewController == nil }
        XCTAssertNil(alert.message)
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        _ = controller.perform(NSSelectorFromString("preferencesButtonTapped"))
        controller.tableView(controller.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
        XCTAssertNil(controller.presentedViewController)
        host.reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed
        copy.release()

        await expectEventually { (controller.presentedViewController as? UIAlertController)?.title == Strings.copyFailed }
        XCTAssertNil(controller.secretPresentation.alert)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
    }

    func testInitialBackupKeepsWalletActionsBusyUntilDismissed() async throws {
        let export = HeldMobileWalletInventory()
        export.holdNextRead()
        defer { export.release() }
        let host = try await MobileWalletOperationHost(newWalletReadStatus: { read, _, _ in
            if read == 2 { export.waitIfHeld() }
            return errSecSuccess
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let before = host.manager.wallets.count

        host.controller.createNewWalletAndShowSecretWords()
        await fulfillment(of: [export.entered], timeout: 5)

        XCTAssertEqual(host.manager.wallets.count, before + 1)
        XCTAssertFalse(host.controller.view.isUserInteractionEnabled)
        XCTAssertTrue(host.controller.navigationItem.rightBarButtonItems?.allSatisfy { !$0.isEnabled } == true)
        host.controller.createNewWalletAndShowSecretWords()
        _ = host.controller.perform(NSSelectorFromString("preferencesButtonTapped"))
        XCTAssertNil(host.controller.presentedViewController)

        export.release()
        await expectEventually(timeout: 5) {
            host.controller.secretPresentation.alert?.viewIfLoaded?.window != nil &&
                host.controller.secretPresentation.alert?.isBeingPresented == false
        }
        XCTAssertFalse(host.controller.view.isUserInteractionEnabled)
        XCTAssertEqual(host.manager.wallets.count, before + 1)

        host.controller.secretPresentation.invalidate()
        await expectEventually { host.controller.presentedViewController == nil }
        XCTAssertTrue(host.controller.view.isUserInteractionEnabled)
        XCTAssertTrue(host.controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
    }

    func testInitialBackupLocksInsteadOfOfferingRetryWhenPasswordDisappears() async throws {
        for read in 1...4 {
            try await assertInitialBackupLocksWhenPasswordDisappears(onRead: read)
        }
    }

    private func assertInitialBackupLocksWhenPasswordDisappears(onRead: Int) async throws {
        let credentials = Mutex<PasswordKeychainFixture?>(nil)
        let host = try await MobileWalletOperationHost(newWalletReadStatus: { read, reader, _ in
            guard read == onRead else { return errSecSuccess }
            reader.passwordData = nil
            credentials.withLock { $0 }?.passwordData = nil
            return errSecSuccess
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let before = host.manager.wallets.count
        credentials.withLock { $0 = host.access.keychain }

        host.controller.createNewWalletAndShowSecretWords()

        await expectEventually(timeout: 5) { host.access.access.isLocked }
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testInitialBackupLocksWhenReloadObservesPasswordLossDuringValidation() async throws {
        let passwordRead = HeldMobileWalletInventory()
        let host = try await MobileWalletOperationHost(newWalletReadStatus: { read, _, _ in
            if read == 1 { passwordRead.holdNextRead() }
            return errSecSuccess
        }, afterPasswordRead: { passwordRead.waitIfHeld() })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { passwordRead.release(); host.close() }
        let before = host.manager.wallets.count

        host.controller.createNewWalletAndShowSecretWords()
        await fulfillment(of: [passwordRead.entered], timeout: 5)
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        host.setStoredPassword(nil)
        await assertWalletReload(host.manager)
        XCTAssertTrue(host.access.access.isLocked)
        passwordRead.release()

        await expectEventually(timeout: 5) { host.access.access.isLocked }
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testInitialBackupDoesNotOfferRetryForARemovedOrReplacedWallet() async throws {
        for replaced in [false, true] {
            let changedID = Mutex<String?>(nil)
            let host = try await MobileWalletOperationHost(newWalletReadStatus: { read, reader, id in
                guard read == 1 else { return errSecSuccess }
                reader.walletData[id] = replaced ? WalletCoreProxyTestVectors.ownedMnemonicWalletJSON : nil
                reader.attributes = reader.walletData.keys.map { reader.walletAttributes(id: $0) }
                changedID.withLock { $0 = id }
                return errSecSuccess
            })
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let existing = try XCTUnwrap(host.manager.wallets.first)

            host.controller.createNewWalletAndShowSecretWords()

            await expectEventually(timeout: 5) {
                changedID.withLock { $0 != nil } && host.controller.view.isUserInteractionEnabled
            }
            let id = try XCTUnwrap(changedID.withLock { $0 })
            XCTAssertNotEqual(id, existing.id)
            XCTAssertEqual(host.manager.currentWallet(id: id)?.accounts, replaced ? existing.accounts : nil)
            let alert = host.controller.presentedViewController as? UIAlertController
            XCTAssertNotEqual(alert?.message, String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords))
            XCTAssertNil(host.controller.secretPresentation.alert)
            XCTAssertFalse(host.access.access.isLocked)
        }
    }

    func testInitialBackupFailureRestoresWalletActions() async throws {
        let host = try await MobileWalletOperationHost(newWalletReadStatus: { read, _, _ in
            read == 2 ? errSecInteractionNotAllowed : errSecSuccess
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let before = host.manager.wallets.count

        host.controller.createNewWalletAndShowSecretWords()

        await expectEventually(timeout: 5) {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
        }
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        XCTAssertTrue(host.controller.view.isUserInteractionEnabled)
        XCTAssertTrue(host.controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
        XCTAssertNil(host.controller.secretPresentation.alert)
    }

    func testCancellingInitialBackupDoesNotEnableActionsBeforeCreationCompletes() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.inventory.release(); host.close() }
        let before = host.manager.wallets.count
        host.inventory.holdNextRead()

        host.controller.createNewWalletAndShowSecretWords()
        await fulfillment(of: [host.inventory.entered], timeout: 5)
        host.controller.secretPresentation.invalidate()

        XCTAssertFalse(host.controller.view.isUserInteractionEnabled)
        host.controller.createNewWalletAndShowSecretWords()
        host.inventory.release()
        await expectEventually(timeout: 5) { host.controller.view.isUserInteractionEnabled }
        XCTAssertEqual(host.manager.wallets.count, before + 1)
        XCTAssertNil(host.controller.presentedViewController)
    }

    func testReturningToAccountListKeepsActionsDisabledUntilCancelledCreationSettles() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.inventory.release(); host.close() }
        let controller = host.controller
        let window = try XCTUnwrap(controller.view.window)
        let wallets = host.manager.wallets
        let stored = host.reader.walletData
        host.inventory.holdNextRead()
        controller.createNewWalletAndShowSecretWords()
        await fulfillment(of: [host.inventory.entered], timeout: 5)
        XCTAssertFalse(controller.view.isUserInteractionEnabled)

        let replacement = ReplacementViewController()
        window.rootViewController = replacement
        await fulfillment(of: [replacement.appeared], timeout: 3)
        XCTAssertNil(controller.view.window)
        window.rootViewController = controller
        await fulfillment(of: [replacement.disappeared], timeout: 3)
        await expectEventually { controller.view.window === window && controller.validateSecretPresentation() }
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.allSatisfy { !$0.isEnabled } == true)

        host.inventory.release()
        await expectEventually { controller.view.isUserInteractionEnabled }
        XCTAssertTrue(controller.navigationItem.rightBarButtonItems?.allSatisfy(\.isEnabled) == true)
        XCTAssertEqual(host.reader.walletData, stored)
        XCTAssertEqual(host.manager.wallets, wallets)
        XCTAssertNil(controller.secretPresentation.alert)
        XCTAssertNil(controller.presentedViewController)
    }

    func testExternalDeletionWithFailedRefreshRejectsRetainedCopyAddress() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let account = try XCTUnwrap(wallet.accounts.first)
        let before = UIPasteboard.general.changeCount
        host.reader.attributes = []
        host.reader.walletData = [:]
        host.reader.attributesStatus = errSecInteractionNotAllowed

        await host.manager.handleExternalWalletStoreChange().value
        host.controller.copyAddress(account, wallet: wallet)

        XCTAssertEqual(host.manager.loadState, .failed(.unavailable))
        XCTAssertEqual(host.manager.walletsForDisplay, [wallet])
        XCTAssertNil(host.manager.reviewCatalog())
        XCTAssertEqual(UIPasteboard.general.changeCount, before)
    }

    func testInitialBackupReadFailureExplainsHowToRetry() async throws {
        let host = try await MobileWalletOperationHost()
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        let wallet = try XCTUnwrap(host.manager.wallets.first)
        let token = try XCTUnwrap(host.controller.beginSecretPresentation())
        let challenge = try await host.manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        host.reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed

        host.controller.showKey(wallet: wallet, specificAccount: nil, authorization: grant, initialBackupToken: token)
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
        }
        let alert = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.message, String(format: Strings.createdWalletBackupHelp, Strings.showSecretWords))
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertEqual(host.manager.wallets, [wallet])
    }

    func testRecoveryBackupReportsTransientDecodeFailureBeforeAndAfterAuthentication() async throws {
        for alreadyAuthenticated in [false, true] {
            let failNext = Mutex(false)
            let host = try await MobileWalletOperationHost(prepareWalletRead: { reader in
                reader.walletReadStatuses["mobile-authentication"] = failNext.withLock { fail in
                    defer { fail = false }
                    return fail ? errSecDecode : errSecSuccess
                }
            })
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
            host.reader.walletData["broken"] = Data()
            await assertWalletReload(host.manager, succeeds: false)
            let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
            XCTAssertTrue(host.manager.offersWalletRecovery)

            if !alreadyAuthenticated { failNext.withLock { $0 = true } }
            host.controller.authenticateForExport(wallet, specificAccount: nil)
            if alreadyAuthenticated {
                await fulfillment(of: [host.authentication.entered], timeout: 3)
                failNext.withLock { $0 = true }
                host.authentication.complete()
            }

            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
            }
            XCTAssertTrue(host.manager.canExport(wallet))
            XCTAssertNil(host.controller.secretPresentation.alert)
        }
    }

    func testRecoveryReportsWalletReadFailureDuringFinalDisplayValidation() async throws {
        try await assertRecoveryPresentationFailure(errSecInteractionNotAllowed)
    }

    func testFinalDisplayDecodeFailureKeepsRecoverableWalletWhenInventoryIsUnavailable() async throws {
        try await assertRecoveryPresentationFailure(errSecDecode)
    }

    private func assertRecoveryPresentationFailure(_ status: OSStatus) async throws {
        let failingRead = Mutex<Int?>(nil)
        let finalRead = expectation(description: "Wallet read for final display validation")
        let host = try await MobileWalletOperationHost(prepareWalletRead: { reader in
            if failingRead.withLock({ $0 }) == reader.walletReadCount + 1 {
                reader.walletReadStatuses["mobile-authentication"] = status
                finalRead.fulfill()
            } else if status == errSecDecode {
                reader.walletReadStatuses["mobile-authentication"] = errSecSuccess
            }
        })
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
        host.reader.walletData["broken"] = Data()
        await assertWalletReload(host.manager, succeeds: false)
        let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
        XCTAssertTrue(host.manager.offersWalletRecovery)
        host.controller.authenticateForExport(wallet, specificAccount: nil)
        await fulfillment(of: [host.authentication.entered], timeout: 3)
        if status == errSecDecode { host.reader.attributesStatus = errSecIO }
        failingRead.withLock { $0 = host.reader.walletReadCount + 3 }
        host.authentication.complete()

        await fulfillment(of: [finalRead], timeout: 5)
        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
        }
        XCTAssertTrue(host.manager.offersWalletRecovery)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertNil(host.controller.secretPresentation.alert)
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

    private func assertCopyDecodeFailure(inRecovery: Bool) async throws {
        let reads = Mutex<Int?>(nil)
        try await assertCopyFailure(inRecovery: inRecovery, prepareWalletRead: { reader in
            reads.withLock { count in
                guard let previous = count else { return }
                count = previous + 1
                reader.walletReadStatuses["mobile-authentication"] = previous == 0 ? errSecDecode : errSecSuccess
            }
        }) { _, _ in
            reads.withLock { $0 = 0 }
        }
        XCTAssertGreaterThanOrEqual(reads.withLock { $0 ?? 0 }, 2)
    }

    func testCopyReportsMalformedPasswordWithoutChangingClipboard() async throws {
        try await assertCopyFailure { host, _ in host.setStoredPassword(Data()) }
    }

    func testCopyReportsMissingPasswordWithoutChangingClipboard() async throws {
        try await assertCopyFailure { host, _ in host.setStoredPassword(nil) }
    }

    private func assertCopyFailure(inRecovery: Bool = false,
                                   prepareWalletRead: @escaping @Sendable (KeychainCopyMatchingStub) -> Void = { _ in },
                                   after change: (MobileWalletOperationHost, WalletSnapshot) -> Void) async throws {
        let host = try await MobileWalletOperationHost(prepareWalletRead: prepareWalletRead)
        addTeardownBlock { @MainActor in try await host.tearDown() }
        defer { host.close() }
        if inRecovery {
            host.reader.attributes.append(host.reader.walletAttributes(id: "broken"))
            host.reader.walletData["broken"] = Data()
            await assertWalletReload(host.manager, succeeds: false)
            XCTAssertTrue(host.manager.offersWalletRecovery)
        }
        let wallet = try XCTUnwrap(host.manager.walletsForDisplay.first)
        let token = try XCTUnwrap(host.controller.beginSecretPresentation())
        let challenge = try await host.manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
        let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
        host.controller.showKey(wallet: wallet, specificAccount: nil, authorization: grant, initialBackupToken: token)
        await expectEventually { host.didPerform(.export) }
        let before = UIPasteboard.general.changeCount
        change(host, wallet)
        NotificationCenter.default.post(name: .walletDisplayNamesChanged, object: nil)
        XCTAssertTrue(host.didPerform(.export))

        host.controller.secretPresentation.finish(token, copying: true)

        await expectEventually {
            (host.controller.presentedViewController as? UIAlertController)?.title == Strings.copyFailed
        }
        XCTAssertNil(host.controller.secretPresentation.alert)
        XCTAssertEqual(host.manager.offersWalletRecovery, inRecovery)
        XCTAssertTrue(host.manager.canExport(wallet))
        XCTAssertEqual(UIPasteboard.general.changeCount, before)
    }

    func testManualBackupReportsMalformedOrMissingPasswordAfterUnlock() async throws {
        for password in [Data(), nil] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            host.controller.didTapExportWallet(wallet, specificAccount: nil)
            let warning = try XCTUnwrap(host.controller.presentedViewController as? UIAlertController)
            XCTAssertTrue(warning.actions.contains { $0.title == Strings.iUnderstandTheRisks && $0.isEnabled })
            await expectEventually { warning.viewIfLoaded?.window != nil && !warning.isBeingPresented }
            let reads = host.reader.passwordReadCount
            host.setStoredPassword(password)
            host.controller.authenticateForExport(wallet, specificAccount: nil, dismissing: warning)

            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
            }
            XCTAssertNil(warning.presentingViewController)
            XCTAssertGreaterThan(host.reader.passwordReadCount, reads)
            XCTAssertNil(host.controller.secretPresentation.alert)
            XCTAssertTrue(host.manager.canExport(wallet))
            XCTAssertFalse(host.access.access.isLocked)
        }
    }

    func testManualBackupRetryReportsPersistentWalletReadFailure() async throws {
        for failureDuringExport in [false, true] {
            let host = try await MobileWalletOperationHost()
            addTeardownBlock { @MainActor in try await host.tearDown() }
            defer { host.close() }
            let wallet = try XCTUnwrap(host.manager.wallets.first)
            if failureDuringExport { try await host.begin(.export) }
            host.reader.walletReadStatuses[wallet.id] = errSecInteractionNotAllowed
            let previousReads = host.reader.walletReadCount
            if failureDuringExport { host.authentication.complete() }
            else { host.controller.authenticateForExport(wallet, specificAccount: nil) }

            await expectEventually {
                (host.controller.presentedViewController as? UIAlertController)?.title == Strings.walletBackupFailed
            }
            XCTAssertGreaterThan(host.reader.walletReadCount, previousReads)
            XCTAssertTrue(host.manager.canExport(wallet))
            XCTAssertNil(host.controller.secretPresentation.alert)
        }
    }

    func testBackgroundLocksOnlyAfterTheLastForegroundSceneLeaves() {
        var locks = [WalletAccessController.LockReason]()
        let scenes = MobileWalletSceneTracker { locks.append($0) }
        scenes.update(sceneID: "first", isForeground: true)
        scenes.update(sceneID: "second", isForeground: true)
        scenes.update(sceneID: "first", isForeground: false)
        XCTAssertTrue(locks.isEmpty)

        scenes.update(sceneID: "second", isForeground: true)
        scenes.update(sceneID: "second", isForeground: true)
        XCTAssertTrue(locks.isEmpty)
        scenes.update(sceneID: "second", isForeground: false)
        XCTAssertEqual(locks, [.background])
        scenes.update(sceneID: "second", isForeground: false)
        scenes.remove(sceneID: "second")
        XCTAssertEqual(locks, [.background])
    }

    func testDisconnectingTheLastForegroundSceneLocksOnce() {
        var locks = [WalletAccessController.LockReason]()
        let scenes = MobileWalletSceneTracker { locks.append($0) }
        scenes.update(sceneID: "first", isForeground: true)
        scenes.update(sceneID: "second", isForeground: true)
        scenes.remove(sceneID: "first")
        scenes.remove(sceneID: "unknown")
        XCTAssertTrue(locks.isEmpty)
        scenes.remove(sceneID: "second")
        scenes.remove(sceneID: "second")
        XCTAssertEqual(locks, [.background])
    }

    func testAllRootsLockWithoutStartingAuthenticationUntilUnlockIsSelected() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        var firstAuthentications = 0
        var secondAuthentications = 0
        let first = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { _ in
                firstAuthentications += 1
                return UIViewController()
            })
        let second = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { _ in
                secondAuthentications += 1
                return UIViewController()
            })
        first.loadViewIfNeeded()
        second.loadViewIfNeeded()

        fixture.access.lock(reason: .idle)

        XCTAssertTrue(first.content is MobileWalletLockedViewController)
        XCTAssertTrue(second.content is MobileWalletLockedViewController)
        XCTAssertEqual(firstAuthentications, 0)
        XCTAssertEqual(secondAuthentications, 0)
        let locked = try XCTUnwrap(first.content as? MobileWalletLockedViewController)
        locked.loadViewIfNeeded()
        let unlock = locked.unlockWallet
        unlock()
        XCTAssertEqual(firstAuthentications, 1)
        XCTAssertEqual(secondAuthentications, 0)
        XCTAssertTrue(second.content is MobileWalletLockedViewController)

        try fixture.unlock()

        XCTAssertFalse(first.content is MobileWalletLockedViewController)
        XCTAssertFalse(second.content is MobileWalletLockedViewController)
        fixture.access.lock(reason: .background)
        XCTAssertTrue(first.content is MobileWalletLockedViewController)
        XCTAssertTrue(second.content is MobileWalletLockedViewController)
        XCTAssertEqual(firstAuthentications, 1)
        XCTAssertEqual(secondAuthentications, 0)
    }

    func testRetainedManagementControllerCannotActAfterRelockingAndUnlocking() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let old = WalletAccessViewController(access: NativeWalletAccess(fixture.access))
        let delayed = AccountsListViewController(access: NativeWalletAccess(fixture.access))
        old.loadViewIfNeeded()
        XCTAssertTrue(old.beginWalletAction())

        fixture.access.lock(reason: .background)
        XCTAssertFalse(old.view.isUserInteractionEnabled)
        try fixture.unlock()

        delayed.loadViewIfNeeded()
        XCTAssertFalse(delayed.view.isUserInteractionEnabled)
        XCTAssertTrue(delayed.view.accessibilityElementsHidden)
        XCTAssertFalse(delayed.beginWalletAction())
        XCTAssertFalse(old.beginWalletAction())
        let passwordReads = fixture.keychain.passwordReadCount
        XCTAssertThrowsError(try old.requireCurrentAccess())
        XCTAssertEqual(fixture.keychain.passwordReadCount, passwordReads)
        let current = WalletAccessViewController(access: NativeWalletAccess(fixture.access))
        current.loadViewIfNeeded()
        XCTAssertTrue(current.beginWalletAction())
    }

    func testEachVisibleLockedRootCanReplaceAnotherRootsAuthentication() throws {
        let fixture = WalletAccessTestFixture()
        fixture.access.lock(reason: .idle)
        var firstAttempts = 0
        var secondAttempts = 0
        var firstCancellations = 0
        let first = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { access in
                AuthenticationViewController {
                    firstAttempts += 1
                    access.beginAuthentication { _ in firstCancellations += 1 }
                }
            })
        let second = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { access in
                AuthenticationViewController {
                    secondAttempts += 1
                    access.beginAuthentication(onCancelled: { _ in })
                }
            })
        first.loadViewIfNeeded()
        second.loadViewIfNeeded()
        let firstLocked = try XCTUnwrap(first.content as? MobileWalletLockedViewController)
        let secondLocked = try XCTUnwrap(second.content as? MobileWalletLockedViewController)
        let firstUnlock = firstLocked.unlockWallet
        let secondUnlock = secondLocked.unlockWallet
        let initialGeneration = fixture.access.generation

        firstUnlock()

        XCTAssertEqual(firstAttempts, 1)
        XCTAssertGreaterThan(fixture.access.generation, initialGeneration)
        XCTAssertTrue(first.content is AuthenticationViewController)
        XCTAssertTrue(second.content === secondLocked)
        let firstGeneration = fixture.access.generation

        secondUnlock()

        XCTAssertEqual(secondAttempts, 1)
        XCTAssertEqual(firstCancellations, 1)
        XCTAssertGreaterThan(fixture.access.generation, firstGeneration)
        XCTAssertTrue(second.content is AuthenticationViewController)
        let replacementGeneration = fixture.access.generation
        firstUnlock()
        secondUnlock()
        XCTAssertEqual(firstAttempts, 1)
        XCTAssertEqual(secondAttempts, 1)
        XCTAssertEqual(fixture.access.generation, replacementGeneration)
    }

    func testPasswordEntryPublishesSessionAndRetiresItsOldCallbacks() throws {
        let fixture = WalletAccessTestFixture()
        let controller = PasswordViewController()
        controller.credentials = fixture.credentials
        controller.access = fixture.access
        controller.loadViewIfNeeded()
        controller.passwordTextField.text = "password"

        controller.submit()

        let session = try XCTUnwrap(fixture.access.session)
        XCTAssertTrue(fixture.credentials.validateAccess(session))
        XCTAssertFalse(fixture.access.isLocked)
        XCTAssertTrue(controller.passwordTextField.text?.isEmpty ?? true)
        fixture.access.lock(reason: .background)
        try fixture.unlock()
        let generation = fixture.access.generation
        controller.passwordTextField.text = "password"
        controller.submit()
        XCTAssertEqual(fixture.access.generation, generation, "SECURITY-MUTATION[mobile.retired-form]")
    }

    func testDisappearingBeforeLocalAuthenticationStartsRestoresPasswordEntryOnReturn() async throws {
        let fixture = WalletAccessTestFixture()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let waiting = expectation(description: "Authentication attempt is waiting to start biometrics")
        let delay = TestGate<Void>()
        let controller = PasswordViewController()
        controller.credentials = WalletCredentials(
            keychain: fixture.keychain.keychain, messages: .testingEnglish, authorityID: fixture.authorityID,
            vaultHost: SafariApprovalVaultHost(vault: SafariApprovalVault(fileURL: nil), sourceSnapshot: { nil }),
            authentication: .init(canUseBiometrics: { true }, attemptBiometrics: { _ in
                XCTFail("Biometrics started while the password form was covered")
                return .failed
            })
        )
        controller.access = fixture.access
        controller.waitBeforeLocalAuthentication = {
            waiting.fulfill()
            await delay.wait()
        }
        let navigation = controller.inNavigationController
        let window = UIWindow(windowScene: scene)
        defer {
            fixture.access.lock(reason: .background)
            delay.resolve(())
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        await fulfillment(of: [waiting], timeout: 5)
        guard controller.viewIfLoaded?.window === window, navigation.visibleViewController === controller else {
            return XCTFail("Password form did not appear in its source window")
        }
        let attemptGeneration = fixture.access.generation
        XCTAssertTrue(controller.presentation.showsLogo)

        let cover = UIViewController()
        navigation.pushViewController(cover, animated: false)
        guard await expectEventually({
            navigation.visibleViewController === cover && navigation.transitionCoordinator == nil &&
                cover.viewIfLoaded?.window === window && controller.viewIfLoaded?.window == nil
        }) else { return }
        XCTAssertTrue(controller.parent === navigation)
        XCTAssertEqual(fixture.access.generation, attemptGeneration)
        delay.resolve(())
        guard await expectEventually({ fixture.access.generation > attemptGeneration }) else { return }
        let cancelledGeneration = fixture.access.generation
        XCTAssertFalse(controller.presentation.showsLogo)

        XCTAssertTrue(navigation.popViewController(animated: false) === cover)
        guard await expectEventually({
            navigation.visibleViewController === controller && navigation.transitionCoordinator == nil &&
                controller.viewIfLoaded?.window === window
        }) else { return }
        XCTAssertEqual(fixture.access.generation, cancelledGeneration)
        XCTAssertTrue(fixture.access.isLocked)
        XCTAssertFalse(controller.presentation.showsLogo)
        XCTAssertFalse(navigation.isNavigationBarHidden)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.passwordTextField.isEnabled)
        XCTAssertTrue(controller.presentation.canSubmit)
        controller.passwordTextField.text = "password"
        controller.submit()
        XCTAssertNotNil(fixture.access.session)
    }

    func testWrongPasswordCancellationClearsTheDraftAndRestoresTheForm() async throws {
        let fixture = WalletAccessTestFixture()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let authenticationStarted = expectation(description: "Initial authentication started")
        let authenticationCancelled = expectation(description: "Initial authentication cancelled")
        let authenticationReturned = expectation(description: "Cancelled authentication returned")
        let authenticationResult = TestGate<WalletAuthenticationOutcome>()
        let controller = PasswordViewController()
        controller.credentials = WalletCredentials(
            keychain: fixture.keychain.keychain, messages: .testingEnglish, authorityID: fixture.authorityID,
            vaultHost: SafariApprovalVaultHost(vault: SafariApprovalVault(fileURL: nil), sourceSnapshot: { nil }),
            authentication: .init(canUseBiometrics: { true }, attemptBiometrics: { _ in
                await withTaskCancellationHandler {
                    authenticationStarted.fulfill()
                    let result = await authenticationResult.wait()
                    XCTAssertTrue(Task.isCancelled)
                    authenticationReturned.fulfill()
                    return result
                } onCancel: {
                    authenticationCancelled.fulfill()
                }
            })
        )
        controller.access = fixture.access
        let navigation = controller.inNavigationController
        let window = UIWindow(windowScene: scene)
        addTeardownBlock { @MainActor in
            let presented = controller.presentedViewController ?? navigation.presentedViewController
            fixture.access.lock(reason: .background)
            authenticationResult.resolve(.failed)
            if let presented {
                await withCheckedContinuation { continuation in
                    presented.dismissAfterCurrentTransition(animated: false) { continuation.resume() }
                }
            }
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        await fulfillment(of: [authenticationStarted], timeout: 5)
        guard controller.viewIfLoaded?.window === window, navigation.visibleViewController === controller,
              controller.transitionCoordinator == nil, !controller.isBeingPresented else {
            return XCTFail("Password form did not finish attaching to its source window")
        }
        NotificationCenter.default.post(name: Notification.Name("walletsChanged"), object: nil)
        XCTAssertTrue(controller.presentation.showsLogo)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(controller.presentation.showsLogo)
#if os(iOS)
        XCTAssertTrue(navigation.isNavigationBarHidden)
#endif
        controller.passwordTextField.text = "incorrect-password"

        controller.submit()

        let alert = try XCTUnwrap((controller.presentedViewController ?? navigation.presentedViewController) as? UIAlertController)
        await fulfillment(of: [authenticationCancelled], timeout: 5)
        authenticationResult.resolve(.succeeded)
        await fulfillment(of: [authenticationReturned], timeout: 5)
        await expectEventually(timeout: 5) {
            guard let alert = (controller.presentedViewController ?? navigation.presentedViewController) as? UIAlertController else { return false }
            return alert.viewIfLoaded?.window != nil && !alert.isBeingPresented
        }
        XCTAssertTrue((controller.presentedViewController ?? navigation.presentedViewController) === alert)
        XCTAssertEqual(alert.title, Strings.passwordDoesNotMatch)
        XCTAssertTrue(controller.passwordTextField.text?.isEmpty ?? true)
        XCTAssertFalse(controller.passwordTextField.isFirstResponder)
        XCTAssertTrue(controller.passwordTextField.isEnabled)
        XCTAssertTrue(controller.presentation.canSubmit)
        XCTAssertTrue(navigation.view.isUserInteractionEnabled)
        XCTAssertFalse(navigation.isNavigationBarHidden)
        XCTAssertFalse(controller.presentation.showsLogo)
        XCTAssertTrue(fixture.access.isLocked)
        XCTAssertNil(fixture.access.session)
    }

    func testReplacingAuthenticationLeavesTheOtherSceneUsableWithoutAnotherPrompt() throws {
        let fixture = WalletAccessTestFixture()
        let first = PasswordViewController()
        first.credentials = fixture.credentials
        first.access = fixture.access
        let firstNavigation = first.inNavigationController
        first.loadViewIfNeeded()
        first.simulateAppearance(true)
        first.passwordTextField.text = "discarded draft"

        let second = PasswordViewController()
        second.credentials = fixture.credentials
        second.access = fixture.access
        let secondNavigation = second.inNavigationController
        second.loadViewIfNeeded()
        second.simulateAppearance(true)

        XCTAssertFalse(first.presentation.showsLogo)
        XCTAssertFalse(firstNavigation.isNavigationBarHidden)
        XCTAssertTrue(first.passwordTextField.isEnabled)
        XCTAssertTrue(first.presentation.canSubmit)
        XCTAssertTrue(first.passwordTextField.text?.isEmpty ?? true)
        second.simulateAppearance(false)
        XCTAssertTrue(fixture.access.isLocked)
        first.passwordTextField.text = "password"
        first.submit()
        XCTAssertFalse(fixture.access.isLocked)
        XCTAssertNotNil(fixture.access.session)
        first.simulateAppearance(false)
        withExtendedLifetime(secondNavigation) {}
    }

    func testLockClearsImportDraftAndRejectsRetainedSubmission() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let controller = ImportViewController(access: NativeWalletAccess(fixture.access))
        controller.loadViewIfNeeded()
        controller.textView.text = "disposable secret draft"
        var completed = false
        controller.completion = { _ in completed = true }

        fixture.access.lock(reason: .protectedDataUnavailable)

        XCTAssertTrue(controller.textView.text.isEmpty)
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        XCTAssertNil(controller.completion)
        try fixture.unlock()
        controller.submit()
        XCTAssertFalse(completed)
        XCTAssertFalse(controller.validateCurrentAccess())
    }

    func testAccessibilityScrollRenewsBothAccountTablesButProgrammaticScrollingDoesNot() throws {
        for editing in [false, true] {
            let fixture = WalletAccessTestFixture()
            try fixture.unlock()
            let controller: WalletAccessViewController
            let table: WalletActivityTableView
            if editing {
                let editor = EditAccountsViewController(wallet: WalletSnapshot(id: "accessibility-test", isMnemonic: true, accounts: []),
                                                        walletsManager: ApplicationServices.shared.wallets, access: NativeWalletAccess(fixture.access))
                editor.loadViewIfNeeded()
                controller = editor
                table = editor.tableView
            } else {
                let accounts = AccountsListViewController(access: NativeWalletAccess(fixture.access))
                accounts.loadViewIfNeeded()
                controller = accounts
                table = accounts.tableView
            }
            defer { fixture.access.lock(reason: .background) }
            fixture.advance(by: .seconds(30))
            let beforeScrolling = fixture.scheduler.expirations.count
            let passwordReads = fixture.keychain.passwordReadCount
            table.setContentOffset(CGPoint(x: 0, y: 20), animated: false)
            XCTAssertEqual(fixture.scheduler.expirations.count, beforeScrolling)

            _ = table.accessibilityScroll(.down)

            XCTAssertEqual(fixture.scheduler.expirations.count, beforeScrolling + 1)
            XCTAssertEqual(fixture.keychain.passwordReadCount, passwordReads)
            fixture.advance(by: .seconds(900))
            XCTAssertFalse(table.accessibilityScroll(.down))
            XCTAssertTrue(fixture.access.isLocked)
            try fixture.unlock()
            let afterUnlock = fixture.scheduler.expirations.count
            XCTAssertFalse(table.accessibilityScroll(.up))
            XCTAssertEqual(fixture.scheduler.expirations.count, afterUnlock)
            XCTAssertFalse(controller.validateCurrentAccess())
        }
    }

    func testAccessibilityScrollRenewsImportDraftButProgrammaticScrollingDoesNot() throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let controller = ImportViewController(access: NativeWalletAccess(fixture.access))
        controller.loadViewIfNeeded()
        controller.textView.text = "disposable import draft"
        let scroll = controller.formScrollView
        fixture.advance(by: .seconds(899))
        let beforeScrolling = fixture.scheduler.expirations.count
        scroll.setContentOffset(CGPoint(x: 0, y: 20), animated: false)
        XCTAssertEqual(fixture.scheduler.expirations.count, beforeScrolling)

        _ = scroll.accessibilityScroll(.down)
        fixture.advance(by: .seconds(2))
        XCTAssertTrue(controller.validateCurrentAccess())
        XCTAssertEqual(controller.textView.text, "disposable import draft")

        fixture.access.lock(reason: .background)
        try fixture.unlock()
        let afterUnlock = fixture.scheduler.expirations.count
        XCTAssertFalse(scroll.accessibilityScroll(.up))
        XCTAssertEqual(fixture.scheduler.expirations.count, afterUnlock)
    }

    func testLockWhileLoadingAccountsCannotInstallItsViewAboveTheLockedScreen() throws {
        for locksOnAttachment in [false, true] {
            let fixture = WalletAccessTestFixture()
            try fixture.unlock()
            let retired = LockingViewController(locksOnAttachment: locksOnAttachment) { controller in
                fixture.access.lock(reason: .idle)
                XCTAssertTrue(controller.view.isHidden)
                XCTAssertTrue(controller.view.accessibilityElementsHidden)
            }
            let root = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
                makeAccounts: { _ in retired }, makeAuthentication: { _ in UIViewController() })

            root.loadViewIfNeeded()

            let locked = try XCTUnwrap(root.content as? MobileWalletLockedViewController)
            XCTAssertEqual(root.children.count, 1)
            XCTAssertTrue(root.children.first === locked)
            XCTAssertEqual(root.view.subviews.count, 1)
            XCTAssertTrue(root.view.subviews.first === locked.view)
            XCTAssertFalse(locked.view.isHidden)
            XCTAssertFalse(locked.view.accessibilityElementsHidden)
            XCTAssertNil(retired.parent)
            XCTAssertNil(retired.viewIfLoaded?.superview)
        }
    }

    func testAuthenticationRequestsCoalesceWithoutLoadingSupersededContent() throws {
        let fixture = WalletAccessTestFixture()
        fixture.access.lock(reason: .idle)
        let superseded = UIViewController()
        let final = UIViewController()
        var authenticationRequests = 0
        var unlock: (() -> Void)?
        let root = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { _ in
                authenticationRequests += 1
                if authenticationRequests == 1 {
                    unlock?()
                    unlock?()
                    XCTAssertEqual(authenticationRequests, 1)
                    return superseded
                }
                return final
            })
        root.loadViewIfNeeded()
        let locked = try XCTUnwrap(root.content as? MobileWalletLockedViewController)
        unlock = locked.unlockWallet

        unlock?()

        XCTAssertEqual(authenticationRequests, 2)
        XCTAssertFalse(superseded.isViewLoaded)
        XCTAssertNil(superseded.parent)
        XCTAssertTrue(root.content === final)
        XCTAssertEqual(root.children.count, 1)
        XCTAssertTrue(root.children.first === final)
        XCTAssertFalse(final.view.isHidden)
        XCTAssertTrue(final.view.isUserInteractionEnabled)
        unlock?()
        XCTAssertEqual(authenticationRequests, 2)
    }

    func testLockScrubsTheRootPasswordBeforeReplacingItsPresentation() throws {
        let fixture = WalletAccessTestFixture()
        fixture.access.lock(reason: .idle)
        let password = PasswordViewController()
        password.access = fixture.access
        password.credentials = fixture.credentials
        let navigation = password.inNavigationController
        let root = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { _ in navigation })
        root.loadViewIfNeeded()
        let locked = try XCTUnwrap(root.content as? MobileWalletLockedViewController)
        let unlock = locked.unlockWallet
        unlock()
        password.loadViewIfNeeded()
        password.passwordTextField.text = "secret draft"

        fixture.access.lock(reason: .background)

        XCTAssertTrue(password.passwordTextField.text?.isEmpty != false)
        XCTAssertTrue(navigation.view.isHidden)
        XCTAssertTrue(navigation.view.accessibilityElementsHidden)
        XCTAssertTrue(root.content is MobileWalletLockedViewController)
        XCTAssertNil(navigation.parent)
    }

    func testSceneNotificationsCoverTransientInactivityAndLockOnBackground() throws {
        try withRegistryWindow { fixture, center, window, scene, root, cover, _ in
            let session = try XCTUnwrap(fixture.access.session)
            let generation = fixture.access.generation
            center.post(name: UIScene.willDeactivateNotification, object: NSObject())
            XCTAssertTrue(cover.isHidden)

            center.post(name: UIScene.willDeactivateNotification, object: scene)
            XCTAssertFalse(cover.isHidden)
            XCTAssertTrue(window.subviews.last === cover)
            XCTAssertTrue(root.view.accessibilityElementsHidden)
            XCTAssertTrue(fixture.access.session === session)
            XCTAssertEqual(fixture.access.generation, generation)

            center.post(name: UIScene.didActivateNotification, object: scene)
            XCTAssertTrue(cover.isHidden)
            XCTAssertFalse(root.view.accessibilityElementsHidden)
            XCTAssertTrue(fixture.access.session === session)

            center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
            XCTAssertFalse(cover.isHidden)
            XCTAssertEqual(fixture.access.lockReason, .background)
            XCTAssertTrue(root.content is MobileWalletLockedViewController)
            XCTAssertFalse(fixture.credentials.validateAccess(session))

            center.post(name: UIScene.didActivateNotification, object: scene)
            XCTAssertTrue(cover.isHidden)
            XCTAssertTrue(fixture.access.isLocked)
            XCTAssertTrue(root.content is MobileWalletLockedViewController)
        }
    }

    func testProtectedDataLossKeepsPrivacyCoverThroughLateActivation() throws {
        try withRegistryWindow { fixture, center, _, scene, root, cover, availability in
            let pending = fixture.access.beginAuthentication(onCancelled: { _ in })
            let lateSession = try fixture.makeSession()
            availability.value = false
            center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            XCTAssertFalse(cover.isHidden)
            XCTAssertEqual(fixture.access.lockReason, .protectedDataUnavailable)
            XCTAssertTrue(root.content is MobileWalletLockedViewController)

            center.post(name: UIScene.didActivateNotification, object: scene)
            XCTAssertFalse(cover.isHidden)
            XCTAssertFalse(pending.complete(lateSession))
            XCTAssertTrue(fixture.access.isLocked)

            availability.value = true
            center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            XCTAssertTrue(cover.isHidden)
            XCTAssertTrue(fixture.access.isLocked)
            XCTAssertTrue(root.content is MobileWalletLockedViewController)
        }
    }

    private final class Availability {
        var value = true
    }

    private final class ReplacementViewController: UIViewController {
        let appeared = XCTestExpectation(description: "Replacement appeared")
        let disappeared = XCTestExpectation(description: "Replacement disappeared")

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appeared.fulfill()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            disappeared.fulfill()
        }
    }

    private final class AuthenticationViewController: UIViewController {
        private let authenticate: () -> Void
        private var started = false

        init(authenticate: @escaping () -> Void) {
            self.authenticate = authenticate
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            guard parent != nil, !started else { return }
            started = true
            authenticate()
        }
    }

    private final class LockingViewController: UIViewController {
        private let locksOnAttachment: Bool
        private let lock: (LockingViewController) -> Void

        init(locksOnAttachment: Bool, lock: @escaping (LockingViewController) -> Void) {
            self.locksOnAttachment = locksOnAttachment
            self.lock = lock
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            if !locksOnAttachment { lock(self) }
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil, locksOnAttachment { lock(self) }
        }
    }

    private func withRegistryWindow(
        _ body: (WalletAccessTestFixture, NotificationCenter, UIWindow, UIWindowScene,
                 MobileWalletRootViewController, UIView, Availability) throws -> Void
    ) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let center = NotificationCenter()
        let availability = Availability()
        let registry = MobileWalletSceneRegistry(access: fixture.access, notifications: center,
            protectedDataAvailable: { availability.value })
        let window = UIWindow(windowScene: scene)
        let root = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in UIViewController() }, makeAuthentication: { _ in UIViewController() })
        window.rootViewController = root
        root.loadViewIfNeeded()
        registry.register(window)
        let cover = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "wallet-privacy-cover" })
        defer {
            center.post(name: UIScene.didDisconnectNotification, object: scene)
            window.rootViewController = nil
        }
        try body(fixture, center, window, scene, root, cover, availability)
        withExtendedLifetime(registry) {}
    }

}

@MainActor
private final class MobileWalletOperationHost {
    enum Operation: CaseIterable { case export, delete }

    let access: WalletAccessTestFixture
    let reader = KeychainCopyMatchingStub()
    let inventory = HeldMobileWalletInventory()
    let authentication = HeldMobileWalletAuthentication()
    let manager: WalletsManager
    let controller: AccountsListViewController
    private let window: UIWindow
    private weak var previousKeyWindow: UIWindow?
    private var pendingDismissal: UIViewController?
    private var isClosed = false
    private let deletions = MobileWalletDeletionCount()
    private let vaultHost: SafariApprovalVaultHost
    private let directory: URL
    private let defaultsSuite = "MobileWalletOperationTests.\(UUID().uuidString)"

    init(sceneNotifications: NotificationCenter = .default,
         prepareWalletRead: @escaping @Sendable (KeychainCopyMatchingStub) -> Void = { _ in },
         newWalletReadStatus: (@Sendable (Int, KeychainCopyMatchingStub, String) -> OSStatus)? = nil,
         afterPasswordRead: (@Sendable () -> Void)? = nil) async throws {
        let access = WalletAccessTestFixture(
            password: String(decoding: WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword, as: UTF8.self))
        self.access = access
        try access.unlock()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene)
        controller = AccountsListViewController(access: NativeWalletAccess(access.access))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(defaultsSuite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys = MobileWalletOperationVaultKeys()
        vaultHost = SafariApprovalVaultHost(
            vault: SafariApprovalVault(fileURL: directory.appendingPathComponent("approval-vault"), keyStore: keys),
            defaults: try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: defaultsSuite)),
            integrityKeyStore: keys, sourceSnapshot: { nil })

        let walletID = "mobile-authentication"
        reader.attributes = [reader.walletAttributes(id: walletID)]
        reader.walletData = [walletID: WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let reader = reader
        let inventory = inventory
        let deletions = deletions
        let newWalletReads = Mutex(0)
        manager = WalletsManager(keychain: Keychain(copyMatching: { query, result in
            if (query as NSDictionary)[kSecReturnAttributes as String] as? Bool == true { inventory.waitIfHeld() }
            else if (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.\(walletID)" {
                prepareWalletRead(reader)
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
                afterPasswordRead?()
            }
            return status
        }, add: { query, _ in
            let query = query as NSDictionary
            guard let account = query[kSecAttrAccount as String] as? String,
                  account.hasPrefix("org.lil.wallet.wallet."),
                  let data = query[kSecValueData as String] as? Data else { return errSecParam }
            let id = String(account.dropFirst("org.lil.wallet.wallet.".count))
            reader.walletData[id] = data
            reader.attributes.append(reader.walletAttributes(id: id))
            return errSecSuccess
        }, delete: { query in
            guard (query as NSDictionary)[kSecAttrAccount as String] as? String == "org.lil.wallet.wallet.\(walletID)" else {
                return errSecParam
            }
            deletions.increment()
            reader.attributes = []
            reader.walletData = [:]
            return errSecSuccess
        }), walletSourceMutator: MobileWalletOperationSourceMutator(), notifications: .init(
            postLocalChange: { NotificationCenter.default.post(name: Notification.Name("walletsChanged"), object: nil) },
            postMutation: { NotificationCenter.default.post(name: Notification.Name("walletsChanged"), object: nil) },
            startObserving: { _, _ in }, stopObserving: { _ in }, isExternalChange: { _ in false }
        ), authorityID: access.authorityID)
        manager.approvalVaultHost = vaultHost
        await assertWalletReload(manager)
        controller.walletsManager = manager
        controller.sceneNotifications = sceneNotifications
        controller.authenticate = { [authentication] _, _, _, challenge in await authentication.run(challenge) }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        await expectEventually { self.controller.validateSecretPresentation() }
    }

    func setStoredPassword(_ data: Data?) {
        reader.passwordData = data
        access.keychain.passwordData = data
    }

    func begin(_ operation: Operation) async throws {
        let wallet = try XCTUnwrap(manager.wallets.first)
        switch operation {
        case .export: controller.authenticateForExport(wallet, specificAccount: nil)
        case .delete:
            guard case .confirm(let confirmation) = controller.removal.begin(wallet: wallet) else {
                return XCTFail("Wallet deletion must require confirmation")
            }
            controller.authenticateForRemoval(confirmation)
        }
        let entered = await XCTWaiter.fulfillment(of: [authentication.entered], timeout: 3)
        XCTAssertEqual(entered, .completed)
    }

    func authenticateWhileInactive(_ operation: Operation) async throws -> UIWindowScene {
        try await begin(operation)
        let scene = try XCTUnwrap(window.windowScene)
        var observedInactivity = false
        controller.sceneActivationState = { current in
            XCTAssertTrue(current === scene)
            observedInactivity = true
            return .foregroundInactive
        }
        controller.sceneNotifications.post(name: UIScene.willDeactivateNotification, object: scene)
        authentication.complete()
        await expectEventually { observedInactivity }
        XCTAssertFalse(didPerform(operation))
        return scene
    }

    func didPerform(_ operation: Operation) -> Bool {
        switch operation {
        case .export:
            guard let alert = controller.secretPresentation.alert else { return false }
            return alert.message == WalletCoreProxyTestVectors.walletCoreJSONMnemonic &&
                alert.viewIfLoaded?.window != nil && !alert.isBeingPresented
        case .delete: return deletions.value > 0
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pendingDismissal = controller.presentedViewController
        inventory.release()
        authentication.complete()
        access.access.lock(reason: .background)
    }

    func tearDown() async throws {
        close()
        if let presented = pendingDismissal {
            await withCheckedContinuation { continuation in
                presented.dismissAfterCurrentTransition(animated: false) { continuation.resume() }
            }
            pendingDismissal = nil
        }
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
        await vaultHost.waitForReconciliation()
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        try FileManager.default.removeItem(at: directory)
    }
}

private final class HeldMobileWalletInventory: Sendable {
    let entered = XCTestExpectation(description: "shared inventory read held")
    private let state = Mutex((held: false, reads: 0))
    private let gate = DispatchSemaphore(value: 0)

    var reads: Int { state.withLock { $0.reads } }
    func holdNextRead() { state.withLock { $0.held = true } }
    func release() { gate.signal() }

    func waitIfHeld() {
        guard state.withLock({ state in
            state.reads += 1
            defer { state.held = false }
            return state.held
        }) else { return }
        entered.fulfill()
        XCTAssertEqual(gate.wait(timeout: .now() + 10), .success)
    }
}

private final class HeldMobileWalletAuthentication: Sendable {
    let entered = XCTestExpectation(description: "mobile wallet authentication pending")
    let returned = XCTestExpectation(description: "mobile wallet authentication returned")
    let cancelled = XCTestExpectation(description: "mobile wallet authentication cancelled")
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

private struct MobileWalletOperationSourceMutator: WalletSourceMutating {
    func perform<Payload, Result>(preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void, commit: (Payload) throws -> Result) throws -> Result {
        let prepared = try preparing()
        try beforeCommit()
        return try commit(prepared.payload)
    }
}

private final class MobileWalletDeletionCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
}

private final class MobileWalletOperationVaultKeys: SafariApprovalKeyStoring, SafariApprovalIntegrityKeyStoring {
    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws { throw SafariApprovalVault.Error.unavailable }
    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes { throw SafariApprovalVault.Error.unavailable }
    func availability(identities: [SafariApprovalKeyIdentity]) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] { [:] }
    func removeAll() throws {}
    func loadOrCreate() throws -> SecretBytes { SecretBytes(copying: Data(repeating: 0x47, count: 32)) }
}
#endif

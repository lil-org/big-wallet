import WalletDomain
@testable import WalletAuthority
#if os(iOS) || os(visionOS)
import Security
import UIKit
import XCTest
@testable import Big_Wallet

@MainActor
final class SecretAlertPresentationTests: XCTestCase {
    func testOwningSceneDeactivationRevokesControllerReveal() async throws {
        try await withVisibleAccounts { controller, scene, manager in
            let token = try XCTUnwrap(controller.beginSecretPresentation())
            let presentation = controller.secretPresentation
            let appeared = self.expectation(description: "Secret alert appeared")
            let wallet = try XCTUnwrap(manager.wallets.first)
            let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
            let grant = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
            let secret = try await manager.exportMnemonic(wallet: wallet, authorization: grant)
            presentation.show(secret, title: "Secret", token: token, from: controller) {
                appeared.fulfill()
            }
            await self.fulfillment(of: [appeared], timeout: 3)
            let alert = try XCTUnwrap(presentation.alert)

            NotificationCenter.default.post(name: UIScene.willDeactivateNotification, object: NSObject())
            XCTAssertTrue(presentation.validate(token))
            NotificationCenter.default.post(name: UIScene.willDeactivateNotification, object: scene)

            XCTAssertNil(alert.message)
            XCTAssertNil(presentation.alert)
            XCTAssertFalse(presentation.validate(token))
            presentation.show(WalletExportedSecret(text: "late export"), title: "Secret", token: token, from: controller)
            XCTAssertNil(presentation.alert)
            let dismissed = self.expectation(description: "secret alert dismissed")
            alert.dismissAfterCurrentTransition(animated: false) { dismissed.fulfill() }
            await self.fulfillment(of: [dismissed], timeout: 3)
        }
    }

    func testOccupiedPresenterRetiresValidatedSecretWithoutReplacingTheActiveAlert() async throws {
        try await withVisibleAccounts { controller, _, _ in
            let other = UIAlertController(title: "Other action", message: nil, preferredStyle: .alert)
            other.addAction(UIAlertAction(title: Strings.ok, style: .default))
            controller.present(other, animated: false)
            await expectEventually { controller.presentedViewController === other && !other.isBeingPresented }
            let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true })
            var retirements = 0
            let token = try XCTUnwrap(presentation.begin { retirements += 1 })
            let secret = WalletExportedSecret(text: "test secret")

            presentation.show(secret, title: "Secret", token: token, from: controller)

            await expectEventually { retirements == 1 }
            XCTAssertNil(presentation.alert)
            XCTAssertFalse(secret.withText { _ in XCTFail("An undisplayed secret was retained") })
            XCTAssertTrue(controller.presentedViewController === other)
            other.dismiss(animated: false)
            await expectEventually { controller.presentedViewController == nil }
        }
    }

    func testNavigationRevokesExportBeforeControllerFinishesDisappearing() async throws {
        try await withVisibleAccounts { controller, _, _ in
            let token = try XCTUnwrap(controller.beginSecretPresentation())
            controller.beginAppearanceTransition(false, animated: true)
            defer { controller.endAppearanceTransition() }

            controller.secretPresentation.show(WalletExportedSecret(text: "late export"), title: "Secret", token: token, from: controller)

            XCTAssertNil(controller.secretPresentation.alert)
            XCTAssertFalse(controller.secretPresentation.validate(token))
            XCTAssertNil(controller.beginSecretPresentation())
        }
    }

    private func withVisibleAccounts(_ body: (AccountsListViewController, UIWindowScene, WalletsManager) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let reader = KeychainCopyMatchingStub()
        reader.attributes = [reader.walletAttributes(id: "scene-reveal")]
        reader.walletData = ["scene-reveal": WalletCoreProxyTestVectors.ownedMnemonicWalletJSON]
        reader.passwordData = WalletCoreProxyTestVectors.walletCoreJSONMnemonicPassword
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager)
        let controller = AccountsListViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()),
                                                    services: .testing(wallets: manager))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        await expectEventually { controller.validateSecretPresentation() }
        XCTAssertTrue(controller.viewIfLoaded?.window === window)
        XCTAssertTrue(controller.validateSecretPresentation())
        try await body(controller, scene, manager)
    }

    private final class Presenter: UIViewController {
        var presentedAlerts = [UIAlertController]()
        var delaysCompletion = false
        var pendingCompletion: (() -> Void)?

        @discardableResult
        func show(_ text: String, with presentation: SecretAlertPresentation, token: SecretAlertPresentation.Token) async throws -> UIAlertController {
            presentation.show(WalletExportedSecret(text: text), title: "Secret", token: token, from: self)
            await expectEventually { presentation.alert != nil }
            return try XCTUnwrap(presentation.alert)
        }

        override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
            if let alert = viewControllerToPresent as? UIAlertController {
                presentedAlerts.append(alert)
            }
            if delaysCompletion { pendingCompletion = completion }
            else { completion?() }
        }
    }

    func testRevocationBeforeQueuedPresentationCompletesKeepsSecretHidden() async throws {
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        presenter.delaysCompletion = true
        let alert = try await presenter.show("queued secret", with: presentation, token: token)

        presentation.invalidate()
        alert.loadViewIfNeeded()
        presenter.pendingCompletion?()

        XCTAssertNil(alert.message)
        XCTAssertTrue(alert.view.isHidden)
        XCTAssertFalse(presentation.validate(token))
    }

    func testReadFailureWhileRecheckingOpenBackupReportsOnlyForCurrentPresentation() async throws {
        for remainsActive in [true, false] {
            var active = true
            let failRead = LockedTestValue(false)
            var failures = [Bool]()
            let presenter = Presenter()
            let presentation = SecretAlertPresentation(validateSource: { active }, validateExport: { _ in
                if failRead.value { throw WalletCredentialError.failedToRead(errSecIO) }
                return true
            })
            let secret = WalletExportedSecret(text: "seed words")
            let token = try XCTUnwrap(presentation.begin())
            presentation.show(secret, title: "Secret", token: token, onFailure: { failures.append($0) }, from: presenter)
            await expectEventually { presentation.alert != nil }
            let alert = try XCTUnwrap(presentation.alert)
            active = remainsActive
            failRead.value = true

            presentation.sourceDidChange()

            XCTAssertNil(alert.message)
            await expectEventually { presentation.alert == nil }
            XCTAssertEqual(failures, remainsActive ? [false] : [])
            XCTAssertFalse(secret.withText { _ in XCTFail("Read failure retained the secret") })
        }
    }

    func testDeactivationClearsVisibleSecretAndDisablesRetainedCopyCallback() async throws {
        var copies = [String]()
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true }, copy: { copies.append($0); return true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        let alert = try await presenter.show("disposable secret", with: presentation, token: token)
        alert.loadViewIfNeeded()

        presentation.invalidate()
        presentation.finish(token, copying: true)

        XCTAssertNil(alert.message)
        XCTAssertTrue(alert.view.isHidden)
        XCTAssertNil(presentation.alert)
        XCTAssertFalse(presentation.validate(token))
        XCTAssertTrue(copies.isEmpty)
    }

    func testLateExportCannotReappearAfterReturnToForeground() throws {
        var active = true
        let presentation = SecretAlertPresentation(validateSource: { active }, validateExport: { _ in true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        active = false
        presentation.invalidate()
        active = true

        presentation.show(WalletExportedSecret(text: "late secret"), title: "Secret", token: token, from: presenter)

        XCTAssertTrue(presenter.presentedAlerts.isEmpty)
        XCTAssertFalse(presentation.validate(token))
        XCTAssertNotNil(presentation.begin())
    }

    func testOldCallbackCannotCopyOrDismissANewerReveal() async throws {
        var copies = [String]()
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true }, copy: { copies.append($0); return true })
        let presenter = Presenter()
        let old = try XCTUnwrap(presentation.begin())
        let retainedOldAlert = try await presenter.show("old secret", with: presentation, token: old)
        let current = try XCTUnwrap(presentation.begin())
        try await presenter.show("current secret", with: presentation, token: current)

        presentation.finish(old, copying: true)

        XCTAssertNil(retainedOldAlert.message)
        XCTAssertEqual(presentation.alert?.message, "current secret")
        XCTAssertTrue(copies.isEmpty)
        presentation.finish(current, copying: true)
        await expectEventually { presentation.alert == nil }
        XCTAssertEqual(copies, ["current secret"])
        XCTAssertNil(presentation.alert)
    }

    func testReplacingRevealWhileCopyValidationIsPendingKeepsNewSecret() async throws {
        var copies = [String]()
        let holdCopy = LockedTestValue(false)
        var checkedOldCopy = false
        var pending: CheckedContinuation<Bool, Never>?
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in
            guard holdCopy.value else { return true }
            let result = await withCheckedContinuation { pending = $0 }
            checkedOldCopy = true
            return result
        }, copy: { copies.append($0); return true })
        let presenter = Presenter()
        let old = try XCTUnwrap(presentation.begin())
        let oldAlert = try await presenter.show("old secret", with: presentation, token: old)
        holdCopy.value = true
        presentation.finish(old, copying: true)
        guard await expectEventually({ pending != nil }) else { return }
        defer { pending?.resume(returning: false) }
        XCTAssertNil(oldAlert.message)

        holdCopy.value = false
        let current = try XCTUnwrap(presentation.begin())
        let currentAlert = try await presenter.show("current secret", with: presentation, token: current)
        pending?.resume(returning: true)
        pending = nil
        await expectEventually { checkedOldCopy }
        XCTAssertTrue(presentation.alert === currentAlert)
        XCTAssertEqual(currentAlert.message, "current secret")
        XCTAssertTrue(copies.isEmpty)
    }

    func testInactivePresentationRejectsExportBeforeNotificationArrives() throws {
        var active = true
        let presentation = SecretAlertPresentation(validateSource: { active }, validateExport: { _ in true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        active = false

        presentation.show(WalletExportedSecret(text: "late secret"), title: "Secret", token: token, from: presenter)

        XCTAssertTrue(presenter.presentedAlerts.isEmpty)
        XCTAssertNil(presentation.alert)
    }

    func testCopyChecksActivityEvenBeforeLifecycleNotificationArrives() async throws {
        var active = true
        var copies = [String]()
        let presentation = SecretAlertPresentation(validateSource: { active }, validateExport: { _ in true }, copy: { copies.append($0); return true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        try await presenter.show("secret", with: presentation, token: token)
        active = false

        presentation.finish(token, copying: true)

        XCTAssertTrue(copies.isEmpty)
        XCTAssertNil(presenter.presentedAlerts.first?.message)
        XCTAssertNil(presentation.begin())
    }

    func testCopyRevalidatesTheExportBeforeCatalogNotification() async throws {
        let isCurrent = LockedTestValue(true)
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in isCurrent.value },
            copy: { _ in XCTFail("A replaced source must not be copied"); return false })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        let alert = try await presenter.show("secret", with: presentation, token: token)

        isCurrent.value = false
        presentation.finish(token, copying: true)
        await expectEventually { presentation.alert == nil }

        XCTAssertNil(presentation.alert)
        XCTAssertNil(alert.message)
    }

    func testCopyPreservesAPublicAddressWrittenWhileExportValidationIsPending() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        var starts = 0
        let holdCopy = LockedTestValue(false)
        var pending: CheckedContinuation<Bool, Never>?
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in
            guard holdCopy.value else { return true }
            return await withCheckedContinuation { pending = $0 }
        }, beginCopy: { starts += 1; return true },
           pasteboardChangeCount: { pasteboard.changeCount }, copy: { pasteboard.string = $0; return true })
        let presenter = Presenter()
        let token = try XCTUnwrap(presentation.begin())
        var failures = [Bool]()
        let secret = WalletExportedSecret(text: "secret")
        presentation.show(secret, title: "Secret", token: token, onFailure: { failures.append($0) }, from: presenter)
        await expectEventually { presentation.alert != nil }
        let alert = try XCTUnwrap(presentation.alert)

        holdCopy.value = true
        presentation.finish(token, copying: true)
        guard await expectEventually({ pending != nil }) else { return }
        pasteboard.string = "public address"
        presentation.finish(token, copying: true)
        XCTAssertEqual(starts, 1)
        pending?.resume(returning: true)
        await expectEventually { presentation.alert == nil }

        XCTAssertEqual(pasteboard.string, "public address")
        XCTAssertNil(alert.message)
        XCTAssertEqual(failures, [true])
        XCTAssertFalse(secret.withText { _ in XCTFail("Copy failure retained the secret") })
    }

    func testRejectedCopyReportsFailureOnceAndClearsTheSecret() async throws {
        let presenter = Presenter()
        var attempts = 0
        var failures = [Bool]()
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true },
            copy: { _ in attempts += 1; return false })
        let token = try XCTUnwrap(presentation.begin())
        let secret = WalletExportedSecret(text: "test secret")
        presentation.show(secret, title: "Secret", token: token, onFailure: { failures.append($0) }, from: presenter)
        await expectEventually { presentation.alert != nil }
        let alert = try XCTUnwrap(presentation.alert)

        presentation.finish(token, copying: true)
        await expectEventually { !failures.isEmpty }
        presentation.finish(token, copying: true)

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(failures, [true])
        XCTAssertNil(alert.message)
        XCTAssertFalse(presentation.validate(token))
        XCTAssertFalse(secret.withText { _ in XCTFail("Copy failure retained the secret") })
    }

    func testDoneClearsSecretWithoutCopying() async throws {
        var copies = [String]()
        let presentation = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true }, copy: { copies.append($0); return true })
        let token = try XCTUnwrap(presentation.begin())
        let presenter = Presenter()
        try await presenter.show("secret", with: presentation, token: token)

        presentation.finish(token, copying: false)
        presentation.finish(token, copying: true)

        XCTAssertTrue(copies.isEmpty)
        XCTAssertNil(presenter.presentedAlerts.first?.message)
    }

    func testReleasingPresentationClearsAnAlertRetainedByUIKit() async throws {
        var presentation: SecretAlertPresentation? = SecretAlertPresentation(validateSource: { true }, validateExport: { _ in true })
        let presenter = Presenter()
        let token = try XCTUnwrap(presentation?.begin())
        try await presenter.show("secret", with: XCTUnwrap(presentation), token: token)

        presentation = nil

        XCTAssertNil(presenter.presentedAlerts.first?.message)
    }
}
#endif

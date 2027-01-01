#if os(iOS) || os(visionOS)
import Security
import UIKit
import SwiftUI
import XCTest
import WalletDomain
@testable import WalletAuthority
@testable import Big_Wallet

final class MobileTestWindowHost: UIViewController {
    private(set) var appeared = false

    func embed(_ controller: UIViewController, frame: CGRect? = nil) {
        addChild(controller)
        controller.view.frame = frame ?? view.bounds
        if frame == nil { controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight] }
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
    }
}

extension UIViewController {
    func simulateAppearance(_ appearing: Bool, animated: Bool = false) {
        beginAppearanceTransition(appearing, animated: animated)
        endAppearanceTransition()
    }
}

@MainActor
final class MobileSecretLifetimeTests: XCTestCase {
    private enum Failure: Error { case failed }

#if os(iOS)
    func testOversizedImportCanScrollToPasteAboveTheKeyboard() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = ImportViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()), store: WalletListServices.testing().wallets)
        let navigation = controller.inNavigationController
        let container = MobileTestWindowHost()
        window.rootViewController = container
        navigation.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        container.embed(navigation)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        guard await expectEventually({ container.appeared }) else { return }
        window.layoutIfNeeded()
        controller.textView.text = String(repeating: "A", count: WalletImportLimits.maximumInputBytes + 1)
        controller.textViewDidChange(controller.textView)
        await expectEventually(timeout: 5) { controller.importState.inputError == Strings.importInputTooLarge }
        controller.view.layoutIfNeeded()
        let scroll = controller.formScrollView
        let keyboardConstraint = try XCTUnwrap(controller.view.constraints.first {
            $0.firstItem === scroll && $0.firstAttribute == .bottom &&
            $0.secondItem === controller.view.keyboardLayoutGuide && $0.secondAttribute == .top
        })
        let keyboardTop = scroll.frame.minY + 240
        keyboardConstraint.isActive = false
        scroll.bottomAnchor.constraint(equalTo: controller.view.topAnchor, constant: keyboardTop).isActive = true
        controller.view.layoutIfNeeded()
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        let host = try XCTUnwrap(controller.children.first as? UIHostingController<WalletImportScreen>)
        let footer = UIHostingController(rootView: host.rootView.actions.dynamicTypeSize(.accessibility5))
        let width = scroll.bounds.width - 40
        let height = footer.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        XCTAssertTrue(host.rootView.actions.canPaste)
        XCTAssertGreaterThanOrEqual(height, 44)
        let paste = CGRect(x: 20, y: scroll.contentSize.height - 24 - height, width: (width - 12) / 2, height: height)
        let input = controller.textView.convert(controller.textView.bounds, to: scroll)
        let message = CGRect(x: 16, y: input.maxY + 6, width: scroll.bounds.width - 32,
                             height: paste.minY - 24 - input.maxY - 6)
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: navigation.traitCollection)
        XCTAssertGreaterThanOrEqual(message.height + 1, font.lineHeight)
        for rect in [message, paste] {
            scroll.scrollRectToVisible(rect, animated: false)
            XCTAssertTrue(scroll.bounds.insetBy(dx: -1, dy: -1).contains(rect))
            let visibleRect = controller.view.convert(rect, from: scroll)
            XCTAssertLessThanOrEqual(visibleRect.maxY, keyboardTop + 1)
        }
        let center = scroll.convert(CGPoint(x: paste.midX, y: paste.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(center, with: nil))
        XCTAssertTrue(hit === host.view || hit.isDescendant(of: host.view))
        XCTAssertFalse(hit.isDescendant(of: controller.textView))
    }
#endif

    func testImportScrollAreaTracksWrappedContentAfterResizing() async throws {
        let store = WalletImportFixture()
        store.validate = { _ in .inputTooLarge }
        let controller = ImportViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()), store: store)
        let navigation = controller.inNavigationController
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let container = MobileTestWindowHost()
        window.rootViewController = container
        navigation.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        container.embed(navigation, frame: CGRect(x: 0, y: 0, width: 320, height: 540))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        guard await expectEventually({ container.appeared }) else { return }
        window.layoutIfNeeded()
        controller.textView.text = "oversized test input"
        controller.textViewDidChange(controller.textView)
        guard await expectEventually({ controller.importState.inputError != nil }) else { return }
        let host = try XCTUnwrap(controller.children.first as? UIHostingController<WalletImportScreen>)
        let scroll = controller.formScrollView
        for width: CGFloat in [320, 620, 320] {
            navigation.view.frame.size.width = width
            navigation.view.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            await Task.yield()
            let expected = host.sizeThatFits(in: CGSize(width: scroll.bounds.width, height: .greatestFiniteMagnitude))
            XCTAssertEqual(scroll.contentSize.height, expected.height, accuracy: 2, "Width \(width)")
            let field = controller.textView.convert(controller.textView.bounds, to: scroll)
            XCTAssertGreaterThan(field.minY, 0)
            XCTAssertLessThan(field.maxY, scroll.contentSize.height - 44)
        }
    }

    func testOversizedImportExplainsTheLimitUntilTheInputIsCorrected() async throws {
        let controller = try makeImportController()
        controller.importer.validate = { $0 == "oversized" ? .inputTooLarge : .valid }
        controller.textView.text = "oversized"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.inputError == Strings.importInputTooLarge }
        XCTAssertFalse(controller.importState.canSubmit)
        controller.textView.text = "valid draft"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        XCTAssertNil(controller.importState.inputError)
    }

    func testImportSubmissionIsExclusiveAndCancellationTracksCommitPhase() async throws {
        let controller = try makeImportController()
        let navigation = controller.inNavigationController
        let preparation = TestGate<Bool>()
        let result = TestDeferred<WalletSnapshot>()
        let preparing = expectation(description: "preparing store")
        let importing = expectation(description: "importing wallet")
        var imports = 0
        controller.importer.prepareStore = {
            preparing.fulfill()
            return await preparation.wait()
        }
        controller.importer.importWallet = { _, _, _ in
            imports += 1
            importing.fulfill()
            return try await result.value()
        }
        controller.textView.text = "exclusive import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }

        controller.submit()
        controller.submit()
        await fulfillment(of: [preparing], timeout: 2)
        XCTAssertFalse(controller.importState.canSubmit)
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.navigationItem.leftBarButtonItem?.isEnabled == true)
        XCTAssertTrue(navigation.isModalInPresentation)

        preparation.resolve(true)
        await fulfillment(of: [importing], timeout: 2)
        XCTAssertFalse(controller.navigationItem.leftBarButtonItem?.isEnabled == true)
        XCTAssertTrue(navigation.isModalInPresentation)
        controller.submit()
        result.resolve(.failure(Failure.failed))
        await expectEventually { !controller.presentedAlerts.isEmpty }

        XCTAssertEqual(imports, 1)
        XCTAssertFalse(navigation.isModalInPresentation)
        XCTAssertTrue(controller.importState.canSubmit)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.navigationItem.leftBarButtonItem?.isEnabled == true)
        controller.cancelImport()
    }

    func testCancellingKeystorePromptRestoresEditableDraftWithoutImporting() async throws {
        let controller = try makeImportController()
        let shown = expectation(description: "keystore prompt shown")
        let prompt = LocalAuthentication.AlertRequest(show: { _, _ in shown.fulfill() },
            dismiss: { _, _, completion in completion() })
        controller.makePasswordPrompt = { prompt }
        controller.importer.validate = { _ in .requiresPassword }
        var imports = 0
        controller.importer.importWallet = { _, _, _ in imports += 1; return self.wallet() }
        controller.textView.text = "encrypted import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [shown], timeout: 2)
        XCTAssertFalse(controller.importState.canSubmit)

        prompt.finish(nil)
        await expectEventually { controller.importState.canSubmit }

        XCTAssertEqual(imports, 0)
        XCTAssertEqual(controller.textView.text, "encrypted import")
        XCTAssertTrue(controller.importState.phase.acceptsInput)
        XCTAssertFalse(controller.isRetired)
        controller.cancelImport()
    }

    func testImportRetriesFailedStoreWithoutDiscardingItsDraft() async throws {
        let reader = KeychainCopyMatchingStub()
        reader.attributesStatus = errSecInteractionNotAllowed
        let manager = WalletsManager(keychain: Keychain(copyMatching: reader.copyMatching))
        await assertWalletReload(manager, succeeds: false)
        let controller = try makeImportController()
        var preparations = 0
        var imports = 0
        controller.importer.prepareStore = {
            preparations += 1
            if manager.isStoreReady { return true }
            return await manager.reloadFromStore()
        }
        controller.importer.importWallet = { input, password, _ in
            XCTAssertTrue(manager.isStoreReady)
            XCTAssertEqual(input, "recoverable import")
            XCTAssertNil(password)
            imports += 1
            return self.wallet()
        }
        controller.textView.text = "recoverable import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await expectEventually { !controller.presentedAlerts.isEmpty }

        XCTAssertEqual(imports, 0)
        XCTAssertEqual(controller.presentedAlerts.last?.title, Strings.failedToLoad)
        XCTAssertEqual(controller.textView.text, "recoverable import")
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertEqual(controller.importState.submitTitle, Strings.tryAgain)
        XCTAssertFalse(controller.isRetired)

        reader.attributesStatus = errSecSuccess
        controller.submit()
        await expectEventually { controller.dismissals == 1 }
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(imports, 1)
        XCTAssertTrue(controller.textView.text.isEmpty)
    }

    func testCancelOrLockDuringImportRecoveryPreventsLateImport() async throws {
        for lock in [false, true] {
            let fixture = WalletAccessTestFixture()
            try fixture.unlock()
            let controller = try makeImportController(access: fixture.access)
            let result = TestGate<Bool>()
            defer { result.resolve(false) }
            let entered = expectation(description: "store recovery entered")
            let returned = expectation(description: "store recovery returned")
            var imports = 0
            controller.importer.prepareStore = {
                entered.fulfill()
                let ready = await result.wait()
                returned.fulfill()
                return ready
            }
            controller.importer.importWallet = { _, _, _ in imports += 1; return self.wallet() }
            controller.textView.text = "discarded import"
            controller.textViewDidChange(controller.textView)
            await expectEventually { controller.importState.canSubmit }
            controller.submit()
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(controller.navigationItem.leftBarButtonItem?.isEnabled == true)

            if lock { fixture.access.lock(reason: .background) }
            else { controller.cancelImport() }
            result.resolve(true)
            await fulfillment(of: [returned], timeout: 2)
            await Task.yield()

            XCTAssertEqual(imports, 0)
            XCTAssertTrue(controller.isRetired)
            XCTAssertTrue(controller.textView.text.isEmpty)
            XCTAssertTrue(controller.presentedAlerts.isEmpty)
        }
    }

    func testImportSuccessRetiresDraftBeforeCompletionAndDismissal() async throws {
        let controller = try makeImportController()
        let result = TestGate<WalletSnapshot>()
        let started = expectation(description: "import started")
        let completed = expectation(description: "completion delivered")
        controller.importer.importWallet = { input, password, _ in
            XCTAssertEqual(input, "disposable import")
            XCTAssertNil(password)
            started.fulfill()
            return await result.wait()
        }
        controller.onDismiss = { [weak controller] in
            guard let controller else { return XCTFail("Import controller disappeared before dismissal") }
            XCTAssertTrue(controller.isRetired)
            XCTAssertTrue(controller.textView.text.isEmpty)
        }
        controller.completion = { success in
            XCTAssertTrue(success)
            XCTAssertTrue(controller.isRetired)
            XCTAssertNil(controller.completion)
            XCTAssertTrue(controller.textView.text.isEmpty)
            XCTAssertFalse(controller.view.isUserInteractionEnabled)
            completed.fulfill()
        }
        controller.textView.text = "disposable import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [started], timeout: 2)
        result.resolve(wallet())
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(controller.dismissals, 1)
    }

    func testCanceledImportIgnoresLateSuccessAndRetainedSubmission() async throws {
        let controller = try makeImportController()
        let result = TestGate<WalletSnapshot>()
        let started = expectation(description: "import started")
        let returned = expectation(description: "late import returned")
        var imports = 0
        var completions = 0
        controller.importer.importWallet = { _, _, _ in
            imports += 1
            started.fulfill()
            let wallet = await result.wait()
            returned.fulfill()
            return wallet
        }
        controller.completion = { _ in completions += 1 }
        controller.textView.text = "discarded import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [started], timeout: 2)

        controller.cancelImport()

        XCTAssertTrue(controller.isRetired)
        XCTAssertTrue(controller.textView.text.isEmpty)
        XCTAssertNil(controller.completion)
        result.resolve(wallet())
        await fulfillment(of: [returned], timeout: 2)
        await Task.yield()
        controller.submit()
        XCTAssertEqual(imports, 1)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(controller.dismissals, 1)
    }

    func testFailedImportPreservesEditableDraftForRetry() async throws {
        let controller = try makeImportController()
        let result = TestDeferred<WalletSnapshot>()
        let started = expectation(description: "import started")
        controller.importer.importWallet = { _, _, _ in
            started.fulfill()
            return try await result.value()
        }
        controller.textView.text = "retryable import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [started], timeout: 2)
        result.resolve(.failure(Failure.failed))
        await expectEventually { !controller.presentedAlerts.isEmpty }

        XCTAssertFalse(controller.isRetired)
        XCTAssertTrue(controller.view.isUserInteractionEnabled)
        XCTAssertEqual(controller.textView.text, "retryable import")
        XCTAssertEqual(controller.dismissals, 0)
        controller.cancelImport()
    }

    func testImportChecksStoredCredentialsOnlyWhenSubmitting() async throws {
        for replaced in [false, true] {
            let fixture = WalletAccessTestFixture()
            try fixture.unlock()
            let controller = try makeImportController(access: fixture.access)
            var imports = 0
            controller.importer.importWallet = { _, _, _ in imports += 1; return self.wallet() }
            if replaced { fixture.keychain.passwordData = Data("replacement".utf8) }
            else { fixture.keychain.readStatus = errSecInteractionNotAllowed }
            let passwordReads = fixture.keychain.passwordReadCount

            XCTAssertTrue(controller.textView(controller.textView, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "retryable import"))
            controller.textView.text = "retryable import"
            controller.textViewDidChange(controller.textView)
            await expectEventually { controller.importState.canSubmit }

            XCTAssertEqual(fixture.keychain.passwordReadCount, passwordReads)
            XCTAssertFalse(fixture.access.isLocked)
            controller.submit()
            await expectEventually { controller.isRetired || !controller.presentedAlerts.isEmpty }

            XCTAssertEqual(imports, 0)
            XCTAssertEqual(fixture.keychain.passwordReadCount, passwordReads + 1)
            XCTAssertEqual(fixture.access.isLocked, replaced)
            if replaced {
                XCTAssertTrue(controller.isRetired)
                XCTAssertTrue(controller.textView.text.isEmpty)
            } else {
                XCTAssertFalse(controller.isRetired)
                XCTAssertEqual(controller.textView.text, "retryable import")
                XCTAssertTrue(controller.view.isUserInteractionEnabled)
            }
            fixture.access.lock(reason: .background)
        }
    }

    func testKeystoreImportWaitsForPromptDismissalAndClearsThePassword() async throws {
        let controller = try makeImportController()
        let shown = expectation(description: "keystore prompt shown")
        let imported = expectation(description: "keystore imported")
        var alert: UIAlertController?
        var finishDismissal: (@MainActor @Sendable () -> Void)?
        let prompt = LocalAuthentication.AlertRequest(show: { _, value in
            alert = value
            shown.fulfill()
        }, dismiss: { _, _, completion in finishDismissal = completion })
        controller.makePasswordPrompt = { prompt }
        controller.importer.validate = { _ in .requiresPassword }
        var importCount = 0
        controller.importer.importWallet = { input, password, _ in
            importCount += 1
            XCTAssertEqual(input, "encrypted import")
            XCTAssertEqual(password, "keystore password")
            imported.fulfill()
            throw Failure.failed
        }
        controller.textView.text = "encrypted import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [shown], timeout: 2)
        try XCTUnwrap(alert?.textFields?.first).text = "keystore password"

        prompt.confirm()

        XCTAssertTrue(alert?.textFields?.first?.text?.isEmpty ?? false)
        XCTAssertEqual(importCount, 0)
        let dismiss = try XCTUnwrap(finishDismissal)
        finishDismissal = nil
        dismiss()
        await fulfillment(of: [imported], timeout: 2)
        await expectEventually { !controller.presentedAlerts.isEmpty }
        XCTAssertEqual(controller.textView.text, "encrypted import")
        XCTAssertFalse(controller.isRetired)
        controller.cancelImport()
    }

    func testCancelDuringKeystoreDismissalPreventsImportAndClearsDraft() async throws {
        let controller = try makeImportController()
        let shown = expectation(description: "keystore prompt shown")
        var alert: UIAlertController?
        var finishDismissal: (@MainActor @Sendable () -> Void)?
        let prompt = LocalAuthentication.AlertRequest(show: { _, value in
            alert = value
            shown.fulfill()
        }, dismiss: { _, _, completion in finishDismissal = completion })
        controller.makePasswordPrompt = { prompt }
        controller.importer.validate = { _ in .requiresPassword }
        var imports = 0
        controller.importer.importWallet = { _, _, _ in imports += 1; return self.wallet() }
        controller.textView.text = "encrypted import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [shown], timeout: 2)
        try XCTUnwrap(alert?.textFields?.first).text = "keystore password"
        prompt.confirm()

        controller.cancelImport()
        let dismiss = try XCTUnwrap(finishDismissal)
        finishDismissal = nil
        dismiss()
        await Task.yield()

        XCTAssertEqual(imports, 0)
        XCTAssertTrue(controller.isRetired)
        XCTAssertTrue(controller.textView.text.isEmpty)
        XCTAssertTrue(alert?.textFields?.first?.text?.isEmpty ?? false)
    }

    func testDismissingDuringReturnValidationStopsSubmissionAndRestoresOnlyTheDraftOnCancellation() async throws {
        for result in [WalletsManager.InputValidationResult.valid, .requiresPassword] {
            let controller = try makeImportController()
            let validation = TestGate<Void>()
            let started = expectation(description: "Return validation started")
            let returned = expectation(description: "Return validation returned")
            var validations = 0
            controller.importer.validate = { input in
                XCTAssertEqual(input, "pending import")
                validations += 1
                if validations == 1 {
                    started.fulfill()
                    await validation.wait()
                    XCTAssertTrue(Task.isCancelled)
                    returned.fulfill()
                }
                return result
            }
            controller.importer.importWallet = { _, _, _ in
                XCTFail("A dismissed Return action must not import")
                throw Failure.failed
            }
            controller.textView.text = "pending import"
            let range = NSRange(location: controller.textView.text.utf16.count, length: 0)
            XCTAssertFalse(controller.textView(controller.textView, shouldChangeTextIn: range, replacementText: "\n"))
            await fulfillment(of: [started], timeout: 2)

            let transition = RemovalTransition()
            controller.removalTransition = transition
            controller.removing = true
            controller.beginAppearanceTransition(false, animated: true)
            validation.resolve(())
            await fulfillment(of: [returned], timeout: 2)
            XCTAssertFalse(controller.importState.canSubmit)
            XCTAssertFalse(controller.importState.phase.acceptsInput)
            XCTAssertTrue(controller.presentedAlerts.isEmpty)

            controller.removing = false
            controller.endAppearanceTransition()
            transition.finish(cancelled: true)
            await expectEventually { validations == 2 && controller.importState.canSubmit }
            XCTAssertEqual(controller.textView.text, "pending import")
            XCTAssertTrue(controller.importState.phase.acceptsInput)
            XCTAssertTrue(controller.presentedAlerts.isEmpty)
            XCTAssertEqual(controller.dismissals, 0)
            controller.cancelImport()
        }
    }

    func testTransientAndCanceledRemovalPreserveDraftUntilRemovalCompletes() throws {
        let controller = try makeImportController()
        controller.textView.text = "retained import"
        controller.simulateAppearance(false)
        XCTAssertFalse(controller.isRetired)
        XCTAssertEqual(controller.textView.text, "retained import")

        let transition = RemovalTransition()
        controller.removalTransition = transition
        controller.removing = true
        controller.simulateAppearance(false, animated: true)
        XCTAssertFalse(controller.isRetired)
        transition.finish(cancelled: true)
        XCTAssertFalse(controller.isRetired)
        XCTAssertEqual(controller.textView.text, "retained import")

        controller.simulateAppearance(false, animated: true)
        transition.finish(cancelled: false)
        XCTAssertTrue(controller.isRetired)
        XCTAssertTrue(controller.textView.text.isEmpty)
    }

    func testKeystoreConfirmationRenewsAccessButDelayedDismissalDoesNot() async throws {
        let fixture = WalletAccessTestFixture()
        try fixture.unlock()
        let controller = try makeImportController(access: fixture.access)
        let shown = expectation(description: "keystore prompt shown")
        let imported = expectation(description: "import reached backend")
        let result = TestDeferred<WalletSnapshot>()
        var alert: UIAlertController?
        var finishDismissal: (@MainActor @Sendable () -> Void)?
        let prompt = LocalAuthentication.AlertRequest(show: { _, value in
            alert = value
            shown.fulfill()
        }, dismiss: { _, _, completion in finishDismissal = completion })
        controller.makePasswordPrompt = { prompt }
        controller.importer.validate = { _ in .requiresPassword }
        controller.importer.importWallet = { _, _, _ in
            imported.fulfill()
            return try await result.value()
        }
        controller.textView.text = "encrypted import"
        controller.textViewDidChange(controller.textView)
        await expectEventually { controller.importState.canSubmit }
        controller.submit()
        await fulfillment(of: [shown], timeout: 2)
        try XCTUnwrap(alert?.textFields?.first).text = "keystore password"
        fixture.advance(by: .seconds(100))
        let beforeConfirmation = fixture.scheduler.expirations.count

        prompt.confirm()

        XCTAssertEqual(fixture.scheduler.expirations.count, beforeConfirmation + 1)
        let afterConfirmation = fixture.scheduler.expirations.count
        fixture.advance(by: .seconds(400))
        let dismiss = try XCTUnwrap(finishDismissal)
        finishDismissal = nil
        dismiss()
        await fulfillment(of: [imported], timeout: 2)
        XCTAssertEqual(fixture.scheduler.expirations.count, afterConfirmation)
        fixture.advance(by: .seconds(500))
        XCTAssertFalse(fixture.access.validateCurrentAccess())
        XCTAssertTrue(controller.isRetired)
        await expectEventually { result.isCancelled }
    }

    func testPasswordDisappearanceWaitsForConfirmedTransitionBeforeClearingDrafts() {
        let fixture = WalletAccessTestFixture()
        fixture.keychain.passwordData = nil
        let controller = PasswordController(access: fixture.access)
        controller.passwordToRepeat = "draft-password"
        controller.loadViewIfNeeded()
        controller.passwordTextField.text = "draft-password"
        let transition = RemovalTransition()
        controller.removalTransition = transition
        controller.removing = true

        controller.simulateAppearance(false, animated: true)
        XCTAssertEqual(controller.passwordToRepeat, "draft-password")
        XCTAssertEqual(controller.passwordTextField.text, "draft-password")
        transition.finish(cancelled: true)
        XCTAssertEqual(controller.passwordToRepeat, "draft-password")
        XCTAssertEqual(controller.passwordTextField.text, "draft-password")

        controller.simulateAppearance(false, animated: true)
        transition.finish(cancelled: false)
        XCTAssertNil(controller.passwordToRepeat)
        XCTAssertTrue(controller.passwordTextField.text?.isEmpty ?? true)
    }

    func testRemovingImportFromItsParentRetiresTheDraft() throws {
        let controller = try makeImportController()
        let parent = UIViewController()
        parent.addChild(controller)
        controller.didMove(toParent: parent)
        controller.textView.text = "removed import"

        controller.willMove(toParent: nil)
        controller.removeFromParent()

        XCTAssertTrue(controller.isRetired)
        XCTAssertTrue(controller.textView.text.isEmpty)
    }

    func testTerminalImportClearRemovesOnlyItsAuthenticUndoHistory() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let store = WalletImportFixture()
        store.validate = { _ in .invalid }
        let controller = ImportViewController(access: NativeWalletAccess(try unlockedWalletAccessForTesting()), store: store)
        let host = MobileTestWindowHost()
        window.rootViewController = host
        host.embed(controller)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let input = controller.textView
        let (unrelatedWindow, unrelated, unrelatedHost) = unrelatedInput(in: scene)
        defer {
            controller.cancelImport()
            unrelatedWindow.isHidden = true
            unrelatedWindow.rootViewController = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        XCTAssertTrue(input.becomeFirstResponder())
        let secretUndo = try XCTUnwrap(input.undoManager)
        secretUndo.beginUndoGrouping()
        input.insertText("disposable secret")
        secretUndo.endUndoGrouping()
        XCTAssertTrue(secretUndo.canUndo)
        secretUndo.undo()
        XCTAssertTrue(input.text.isEmpty)
        XCTAssertTrue(secretUndo.canRedo)
        secretUndo.redo()
        XCTAssertEqual(input.text, "disposable secret")
        unrelatedWindow.makeKeyAndVisible()
        guard await expectEventually({ host.appeared && unrelatedHost.appeared }) else { return }
        XCTAssertTrue(unrelated.becomeFirstResponder())
        let unrelatedUndo = try XCTUnwrap(unrelated.undoManager)
        unrelatedUndo.beginUndoGrouping()
        unrelated.insertText("unrelated edit")
        unrelatedUndo.endUndoGrouping()
        XCTAssertTrue(unrelatedUndo.canUndo)
        XCTAssertFalse(secretUndo === unrelatedUndo)

        controller.cancelImport()

        XCTAssertFalse(secretUndo.canUndo)
        secretUndo.undo()
        XCTAssertTrue(input.text.isEmpty)
        XCTAssertTrue(unrelatedUndo.canUndo)
        for _ in 0..<8 where unrelatedUndo.canUndo && !unrelated.text.isEmpty {
            unrelatedUndo.undo()
        }
        XCTAssertTrue(unrelated.text.isEmpty)
        XCTAssertTrue(unrelatedUndo.canRedo)
    }

    func testLockedPasswordControlCannotRestoreAnAuthenticEditThroughUndo() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let fixture = WalletAccessTestFixture()
        fixture.keychain.passwordData = nil
        let controller = PasswordViewController(access: fixture.access)
        controller.passwordToRepeat = "confirmation draft"
        let host = MobileTestWindowHost()
        window.rootViewController = host
        host.embed(controller)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let field = try XCTUnwrap(controller.passwordTextField)
        let (unrelatedWindow, unrelated, unrelatedHost) = unrelatedInput(in: scene)
        defer {
            fixture.access.lock(reason: .background)
            unrelatedWindow.isHidden = true
            unrelatedWindow.rootViewController = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        XCTAssertTrue(field.becomeFirstResponder())
        let originalPasswordUndo = field.undoManager
        originalPasswordUndo?.beginUndoGrouping()
        field.insertText("disposable password")
        originalPasswordUndo?.endUndoGrouping()
        XCTAssertEqual(field.text, "disposable password")

        unrelatedWindow.makeKeyAndVisible()
        guard await expectEventually({ host.appeared && unrelatedHost.appeared }) else { return }
        XCTAssertTrue(unrelated.becomeFirstResponder())
        let unrelatedUndo = try XCTUnwrap(unrelated.undoManager)
        unrelatedUndo.beginUndoGrouping()
        unrelated.insertText("unrelated edit")
        unrelatedUndo.endUndoGrouping()
        XCTAssertTrue(unrelatedUndo.canUndo)
        XCTAssertFalse(originalPasswordUndo === unrelatedUndo)

        fixture.access.lock(reason: .background)

        XCTAssertTrue(field.text?.isEmpty ?? true)
        XCTAssertNil(controller.passwordToRepeat)
        XCTAssertFalse(originalPasswordUndo?.canUndo ?? false,
            "Original manager \(String(describing: originalPasswordUndo.map(ObjectIdentifier.init))) current \(String(describing: field.undoManager.map(ObjectIdentifier.init)))")
        XCTAssertTrue(unrelatedUndo.canUndo)
        for _ in 0..<8 where unrelatedUndo.canUndo && !unrelated.text.isEmpty {
            unrelatedUndo.undo()
        }
        XCTAssertTrue(unrelated.text.isEmpty)
        XCTAssertTrue(unrelatedUndo.canRedo)
        var managers = [UndoManager]()
        for manager in [originalPasswordUndo, field.undoManager].compactMap({ $0 }) {
            if !managers.contains(where: { $0 === manager }) { managers.append(manager) }
        }
        for manager in managers {
            XCTAssertFalse(manager.canUndo)
            XCTAssertFalse(manager.canRedo)
            if !manager.canUndo && !manager.canRedo {
                manager.undo()
                manager.redo()
                XCTAssertTrue(field.text?.isEmpty ?? true)
            }
        }
        XCTAssertTrue(field.text?.isEmpty ?? true)
    }

    func testDynamicPasswordPromptClearsOnlyItsAuthenticHistoryOnConfirmCancelAndLock() async throws {
        enum Finish { case confirm, cancel, lock }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        for finish in [Finish.confirm, .cancel, .lock] {
            let previous = scene.windows.first { $0.isKeyWindow }
            let window = UIWindow(windowScene: scene)
            let fixture = WalletAccessTestFixture()
            try fixture.unlock()
            let host = MobileTestWindowHost()
            let presenter = PasswordPromptOwner(access: NativeWalletAccess(fixture.access))
            window.rootViewController = host
            host.embed(presenter)
            let (unrelatedWindow, unrelated, unrelatedHost) = unrelatedInput(in: scene)
            unrelated.inputView = UIView()
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            defer {
                presenter.prompt?.cancel()
                unrelatedWindow.isHidden = true
                unrelatedWindow.rootViewController = nil
                window.isHidden = true
                window.rootViewController = nil
                previous?.makeKey()
            }
            unrelatedWindow.makeKeyAndVisible()
            guard await expectEventually({ host.appeared && unrelatedHost.appeared }) else { return }
            XCTAssertTrue(unrelated.becomeFirstResponder())
            let unrelatedUndo = try XCTUnwrap(unrelated.undoManager)
            unrelatedUndo.beginUndoGrouping()
            unrelated.insertText("unrelated edit")
            unrelatedUndo.endUndoGrouping()
            XCTAssertTrue(unrelatedUndo.canUndo)
            XCTAssertTrue(unrelated.resignFirstResponder())
            window.makeKeyAndVisible()
            let shown = expectation(description: "real password prompt shown")
            var alert: UIAlertController?
            let prompt = LocalAuthentication.AlertRequest(show: { controller, value in
                alert = value
                value.textFields?.first?.inputView = UIView()
                controller.present(value, animated: false) { shown.fulfill() }
            })
            presenter.prompt = prompt
            let task = Task {
                await prompt.present(from: { presenter }, title: "Password", message: nil, requestsPassword: true)
            }
            await fulfillment(of: [shown], timeout: 3)
            let field = try XCTUnwrap(alert?.textFields?.first)
            XCTAssertTrue(field.becomeFirstResponder())
            let passwordUndo = try XCTUnwrap(field.undoManager)
            XCTAssertFalse(passwordUndo === unrelatedUndo)
            passwordUndo.beginUndoGrouping()
            field.insertText("disposable password")
            passwordUndo.endUndoGrouping()
            XCTAssertEqual(field.text, "disposable password")

            switch finish {
            case .confirm: prompt.confirm()
            case .cancel: prompt.cancel()
            case .lock: fixture.access.lock(reason: .background)
            }
            let result = await task.value

            if case .confirm = finish { XCTAssertEqual(result, "disposable password") }
            else { XCTAssertNil(result) }
            XCTAssertTrue(field.text?.isEmpty ?? true)
            XCTAssertFalse(passwordUndo.canUndo)
            XCTAssertFalse(passwordUndo.canRedo)
            if !passwordUndo.canUndo && !passwordUndo.canRedo {
                passwordUndo.undo()
                passwordUndo.redo()
            }
            XCTAssertTrue(field.text?.isEmpty ?? true)
            unrelatedWindow.makeKeyAndVisible()
            XCTAssertTrue(unrelated.becomeFirstResponder())
            XCTAssertTrue(unrelatedUndo.canUndo)
            for _ in 0..<8 where unrelatedUndo.canUndo && !unrelated.text.isEmpty { unrelatedUndo.undo() }
            XCTAssertTrue(unrelated.text.isEmpty)
            XCTAssertTrue(unrelatedUndo.canRedo)
        }
    }

    private func makeImportController(access: WalletAccessController? = nil) throws -> ImportController {
        let controller = ImportController(testAccess: NativeWalletAccess(try access ?? unlockedWalletAccessForTesting()))
        controller.loadViewIfNeeded()
        return controller
    }

    private func unrelatedInput(in scene: UIWindowScene) -> (UIWindow, UITextView, MobileTestWindowHost) {
        let window = UIWindow(windowScene: scene)
        let controller = MobileTestWindowHost()
        let input = UITextView(frame: CGRect(x: 0, y: 100, width: 300, height: 100))
        controller.view.addSubview(input)
        window.rootViewController = controller
        return (window, input, controller)
    }

    private func wallet() -> WalletSnapshot { .init(id: "imported", isMnemonic: true, accounts: []) }

    private final class ImportController: ImportViewController {
        let importer = WalletImportFixture()

        init(testAccess: NativeWalletAccess) {
            super.init(access: testAccess, store: importer)
        }

        required init?(coder: NSCoder) { nil }

        var presentedAlerts = [UIAlertController]()
        var dismissals = 0
        var onDismiss: (() -> Void)?
        var removing = false
        var removalTransition: RemovalTransition?
        override var isBeingDismissed: Bool { removing }
        override var transitionCoordinator: (any UIViewControllerTransitionCoordinator)? { removalTransition }


        override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
            if let alert = viewControllerToPresent as? UIAlertController { presentedAlerts.append(alert) }
            completion?()
        }

        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            dismissals += 1
            onDismiss?()
            completion?()
        }
    }

    private final class PasswordController: PasswordViewController {
        var removing = false
        var removalTransition: RemovalTransition?
        override var isBeingDismissed: Bool { removing }
        override var transitionCoordinator: (any UIViewControllerTransitionCoordinator)? { removalTransition }

    }

    private final class PasswordPromptOwner: WalletAccessViewController {
        var prompt: LocalAuthentication.AlertRequest?

        override func walletAccessDidLock() {
            super.walletAccessDidLock()
            prompt?.cancel()
        }
    }

    @MainActor
    private final class RemovalTransition: NSObject, UIViewControllerTransitionCoordinator {
        private var completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?
        var isCancelled = false
        let isAnimated = true
        let presentationStyle = UIModalPresentationStyle.pageSheet
        let initiallyInteractive = true
        let isInterruptible = true
        let isInteractive = true
        let transitionDuration: TimeInterval = 1
        let percentComplete: CGFloat = 0.5
        let completionVelocity: CGFloat = 0
        let completionCurve = UIView.AnimationCurve.linear
        let containerView = UIView()
        let targetTransform = CGAffineTransform.identity

        func finish(cancelled: Bool) {
            isCancelled = cancelled
            let completion = completion
            self.completion = nil
            completion?(self)
        }

        func animate(alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?, completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
            self.completion = completion
            return true
        }

        func animateAlongsideTransition(in view: UIView?, animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?, completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
            self.completion = completion
            return true
        }

        func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
#if os(iOS)
        func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
#endif
        func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
        func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    }
}
#endif

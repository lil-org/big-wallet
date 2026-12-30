import SwiftUI
import WalletDomain
@testable import WalletAuthority
import XCTest
@testable import Big_Wallet

@MainActor
final class WalletScreenTests: XCTestCase {
    func testWalletGroupingPreservesSourceOrderAndAccountlessRecovery() throws {
        func account(_ name: String) -> WalletAccount {
            WalletAccount(address: name, coin: .ethereum, derivation: .default,
                          derivationPath: "m/44'/60'/0'/0/0", publicKey: "", extendedPublicKey: "")
        }

        let first = WalletSnapshot(id: "first", isMnemonic: false, accounts: [account("key 1")])
        let hd = WalletSnapshot(id: "hd", isMnemonic: true, accounts: [account("A"), account("B")])
        let empty = WalletSnapshot(id: "recovery", isMnemonic: true, accounts: [])
        let second = WalletSnapshot(id: "second", isMnemonic: false, accounts: [account("key 2")])
        let sections = WalletAccountSection.sections(for: [first, hd, empty, second])

        guard sections.count == 3 else { return XCTFail("Expected two wallets and a group for imported keys") }
        XCTAssertEqual(sections.compactMap(\.mnemonicWallet), [hd, empty])
        XCTAssertEqual(sections[0].entries.map(\.account), hd.accounts)
        XCTAssertTrue(sections[1].entries.isEmpty)
        XCTAssertNil(sections[2].mnemonicWallet)
        XCTAssertEqual(sections[2].entries.map(\.wallet), [first, second])
        let item = try XCTUnwrap(sections[2].entries.first)
        XCTAssertTrue(item.represents(item))
        XCTAssertFalse(item.represents(.init(wallet: second, account: item.account)))
        XCTAssertFalse(item.represents(.init(wallet: first, account: account("changed"))))
    }

#if os(macOS)
    func testWalletWindowAndMenuCommandsAreInstalledWithoutOpeningAnotherWindow() throws {
        let owner = Window.makeController()
        defer { owner.close() }
        let window = try XCTUnwrap(owner.window)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 250, height: 350))
        XCTAssertTrue(window.styleMask.contains([.titled, .closable]))
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.tabbingMode, .disallowed)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertNil(owner.contentViewController)
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let commands = menu.items.flatMap { $0.submenu?.items ?? [] }
        let open = try XCTUnwrap(commands.first { $0.action == #selector(AppDelegate.openWallet(_:)) })
        XCTAssertEqual(open.keyEquivalent, "o")
        XCTAssertTrue(open.target === NSApp.delegate)
        for (action, key) in [(#selector(NSWindow.performClose(_:)), "w"), (#selector(NSText.paste(_:)), "v"),
                              (#selector(NSText.copy(_:)), "c"), (#selector(NSApplication.terminate(_:)), "q")] {
            XCTAssertTrue(commands.contains { $0.action == action && $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command })
        }
    }

    func testOnlyTheActiveWelcomeScreenRespondsToReturn() async throws {
        var starts = 0
        let owner = Window.makeController()
        let window = try XCTUnwrap(owner.window)
        defer { owner.close() }
        let welcome = WelcomeViewController { starts += 1 }
        owner.installContent(welcome, while: { true })
        Window.activateWindow(window)
        guard await expectEventually({ window.isKeyWindow }) else { return }
        XCTAssertTrue(window.makeFirstResponder(nil))
        try sendKeyToWindow("\r", keyCode: 36, window: window)
        XCTAssertEqual(starts, 1)
        owner.installContent(WaitingViewController(reason: Strings.loading), while: { true })
        welcome.submit()
        XCTAssertEqual(starts, 1)
    }

    func testPasswordReturnAndEscapeReachTheActiveDialogOnce() async throws {
        var passwords = [String]()
        var cancellations = 0
        let form = PasswordViewController(configuration: .init(mode: .enter), beginAction: { true }) { action in
            switch action {
            case .cancel: cancellations += 1
            case .submit(let password): passwords.append(password)
            case .retry: XCTFail("Unexpected retry")
            }
        }
        let owner = Window.makeController()
        let window = try XCTUnwrap(owner.window)
        defer { form.retire(); owner.close() }
        owner.contentViewController = form
        Window.activateWindow(window)
        guard await expectEventually({ window.isKeyWindow }) else { return }
        form.passwordTextField.selectText(nil)
        let editor = try XCTUnwrap(form.passwordTextField.currentEditor() as? NSTextView)
        editor.insertText("test-entry", replacementRange: NSRange(location: 0, length: 0))
        form.passwordTextField.validateEditing()
        XCTAssertTrue(form.presentation.canSubmit)
        try sendKeyToWindow("\r", keyCode: 36, window: window, throughApplication: true)
        await expectEventually { passwords.count == 1 }
        XCTAssertEqual(passwords, ["test-entry"])
        XCTAssertTrue(window.firstResponder === editor)
        try sendKeyToWindow("\r", keyCode: 36, window: window, isRepeat: true, throughApplication: true)
        try sendKeyToWindow("\u{1b}", keyCode: 53, window: window, isRepeat: true, throughApplication: true)
        XCTAssertEqual(passwords.count, 1)
        XCTAssertEqual(cancellations, 0)
        XCTAssertTrue(window.makeFirstResponder(nil))
        try sendKeyToWindow("\r", keyCode: 36, window: window, isRepeat: true)
        XCTAssertEqual(passwords.count, 1)
        try sendKeyToWindow("\u{1b}", keyCode: 53, window: window)
        XCTAssertEqual(cancellations, 1)
        form.retire()
        try sendKeyToWindow("\r", keyCode: 36, window: window)
        try sendKeyToWindow("\u{1b}", keyCode: 53, window: window)
        XCTAssertEqual(passwords.count, 1)
        XCTAssertEqual(cancellations, 1)
    }
#else
    func testWalletRootInstallsAuthenticationWithoutWaitingForTheFirstUnlock() throws {
        let fixture = WalletAccessTestFixture()
        let root = MobileWalletRootViewController(access: fixture.access, registerWindow: { _ in })
        root.loadViewIfNeeded()
        let navigation = try XCTUnwrap(root.content as? UINavigationController)
        let form = try XCTUnwrap(navigation.topViewController as? PasswordViewController)
        form.credentials = fixture.credentials
        form.loadViewIfNeeded()
        XCTAssertTrue(form.access === fixture.access)
        XCTAssertTrue(form.passwordTextField.isSecureTextEntry)
        XCTAssertEqual(form.passwordTextField.textContentType, .oneTimeCode)
        XCTAssertEqual(navigation.viewControllers.count, 1)
        fixture.access.lock(reason: .background)
        XCTAssertTrue(root.content is MobileWalletLockedViewController)
        XCTAssertNil(navigation.parent)
    }

    func testKeyboardReturnRetiresThePasswordFieldAndInstallsOneAccountList() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let fixture = WalletAccessTestFixture()
        let form = PasswordViewController()
        form.access = fixture.access
        form.credentials = WalletCredentials(
            keychain: fixture.keychain.keychain, messages: .testingEnglish, authorityID: fixture.authorityID,
            vaultHost: SafariApprovalVaultHost(vault: SafariApprovalVault(fileURL: nil), sourceSnapshot: { nil }),
            authentication: .init(canUseBiometrics: { false }, attemptBiometrics: { _ in .failed })
        )
        var installations = 0
        let accounts = UIViewController()
        let root = MobileWalletRootViewController(
            access: fixture.access, registerWindow: { _ in },
            makeAccounts: { _ in installations += 1; return accounts },
            makeAuthentication: { _ in form.inNavigationController }
        )
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            fixture.access.lock(reason: .background)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let field = form.passwordTextField
        guard await expectEventually(timeout: 5, { field.isFirstResponder && !form.presentation.showsLogo }) else { return }
        field.insertText("password")
        XCTAssertFalse(form.textFieldShouldReturn(field))
        XCTAssertTrue(field.text?.isEmpty == true)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertFalse(form.view.isUserInteractionEnabled)
        guard await expectEventually({ root.content === accounts }) else { return }
        XCTAssertNil(field.window)
        XCTAssertEqual(installations, 1)
        XCTAssertFalse(form.textFieldShouldReturn(field))
        XCTAssertEqual(installations, 1)
    }

#if os(iOS)
    func testKeyboardHandoffIsBoundedAndALockAlwaysTakesPrecedence() async throws {
        enum Outcome { case hidden, locked, missingNotification }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        for outcome in [Outcome.hidden, .locked, .missingNotification] {
            let window = UIWindow(windowScene: scene)
            let fixture = WalletAccessTestFixture()
            let notifications = NotificationCenter()
            let authentication = UIViewController()
            var installations = 0
            var registered = false
            let accounts = UIViewController()
            let root = MobileWalletRootViewController(
                access: fixture.access, keyboardNotifications: notifications, registerWindow: { _ in registered = true },
                makeAccounts: { _ in installations += 1; return accounts },
                makeAuthentication: { _ in authentication }
            )
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer {
                fixture.access.lock(reason: .background)
                window.isHidden = true
                window.rootViewController = nil
                previous?.makeKey()
            }
            guard await expectEventually({ registered && window.isKeyWindow && root.content === authentication }) else { return }
            notifications.post(name: UIResponder.keyboardDidShowNotification, object: nil)
            try fixture.unlock()
            XCTAssertTrue(root.content === authentication)
            XCTAssertEqual(installations, 0)

            switch outcome {
            case .hidden:
                notifications.post(name: UIResponder.keyboardDidHideNotification, object: nil)
            case .locked:
                fixture.access.lock(reason: .background)
                XCTAssertTrue(root.content is MobileWalletLockedViewController)
                notifications.post(name: UIResponder.keyboardDidHideNotification, object: nil)
                XCTAssertTrue(root.content is MobileWalletLockedViewController)
                XCTAssertEqual(installations, 0)
                try fixture.unlock()
            case .missingNotification:
                await expectEventually(timeout: 3) { root.content === accounts }
            }
            XCTAssertTrue(root.content === accounts)
            notifications.post(name: UIResponder.keyboardDidHideNotification, object: nil)
            XCTAssertEqual(installations, 1)
        }
    }
#endif

    func testRecoveryHeaderFitsACompactWidthAndRespondsToResizing() throws {
        let table = WalletActivityTableView()
        table.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        let status = WalletListStatus(message: Strings.walletRecoveryAvailable, showsRetry: true, canRetry: true)
        table.installWalletTitle(Strings.wallets, status: status)
        let header = try XCTUnwrap(table.tableHeaderView)

        func height(at width: CGFloat) -> CGFloat {
            table.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            table.setNeedsLayout()
            table.layoutIfNeeded()
            XCTAssertTrue(table.tableHeaderView === header)
            XCTAssertEqual(header.frame.width, width, accuracy: 1)
            return header.frame.height
        }

        let compact = height(at: 320)
        let wide = height(at: 768)
        XCTAssertGreaterThan(compact, wide)
        XCTAssertGreaterThan(wide, 44)
        XCTAssertEqual(height(at: 320), compact, accuracy: 1)
    }

    func testLaunchLogoIsIncludedOnEveryMobilePlatform() throws {
        let logo = try XCTUnwrap(UIImage(named: "LaunchLogo"))
        XCTAssertEqual(logo.size, CGSize(width: 100, height: 100))
#if os(iOS)
        let screen = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        XCTAssertEqual(screen["UIImageName"] as? String, "LaunchLogo")
        XCTAssertEqual(screen["UIColorName"] as? String, "LaunchBackground")
        let background = try XCTUnwrap(UIColor(named: "LaunchBackground"))
        for style: UIUserInterfaceStyle in [.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            var white: CGFloat = 0
            XCTAssertTrue(background.resolvedColor(with: traits).getWhite(&white, alpha: nil))
            XCTAssertEqual(white, style == .dark ? 0 : 1, accuracy: 0.01)
        }
#endif
    }
#endif
}

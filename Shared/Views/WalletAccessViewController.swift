import WalletAuthority
#if os(macOS)
import AppKit
typealias WalletPlatformViewController = NSViewController
#else
import UIKit
typealias WalletPlatformViewController = UIViewController
#endif

@MainActor
struct NativeWalletAccess {
    let controller: WalletAccessController
    let generation: UInt64

    init(_ controller: WalletAccessController) {
        self.controller = controller
        generation = controller.generation
    }

    @discardableResult
    func validateCurrentAccess() -> Bool {
        return controller.validateCurrentAccess(expectedGeneration: generation)
    }

    var hasCurrentPresentation: Bool {
        return controller.matchesPresentation(generation)
    }

    func beginAction() -> Bool {
        controller.recordInteraction(expectedGeneration: generation)
    }

    func requireCurrentAccess() throws -> WalletAccessSession {
        return try controller.requireCurrentAccess(expectedGeneration: generation)
    }
}

@MainActor
class WalletAccessViewController: WalletPlatformViewController {
    let walletAccess: NativeWalletAccess

    init(access: NativeWalletAccess) {
        walletAccess = access
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    var hasCurrentWalletPresentation: Bool { walletAccess.hasCurrentPresentation }

    @discardableResult
    func beginWalletAction() -> Bool { walletAccess.beginAction() }

    @discardableResult
    func validateCurrentAccess() -> Bool { walletAccess.validateCurrentAccess() }

    func requireCurrentAccess() throws -> WalletAccessSession { try walletAccess.requireCurrentAccess() }

#if !os(macOS)
    var access: WalletAccessController { walletAccess.controller }

    override func viewDidLoad() {
        super.viewDidLoad()
        access.addObserver(self)
        if !hasCurrentWalletPresentation {
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
        }
    }

    isolated deinit { walletAccess.controller.removeObserver(self) }

    func walletAccessDidLock() {
        viewIfLoaded?.endEditing(true)
        viewIfLoaded?.isUserInteractionEnabled = false
        viewIfLoaded?.accessibilityElementsHidden = true
        clearPresentedWalletInputs()
        dismissPresentedWalletContent()
    }
#endif
}

#if !os(macOS)
extension WalletAccessViewController: WalletAccessObserver {}
#endif

import WalletDomain
import WalletAuthority
// ∅ 2026 lil org

import UIKit

let screenshotMode = false
let isXCTestHostedLaunch = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    static let services = ApplicationServices()
    private var startupTask: Task<Void, Never>?
    
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        guard !isXCTestHostedLaunch else { return true }
        let backgroundTask = ApprovalBackgroundActivity.make(using: application)
        startupTask = Task { [services = Self.services] in
            await services.wallets.start()
            await services.startVaultReconciliation(backgroundTask: backgroundTask, protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification)
#if BW_SAFARI_VM_TESTING
            await services.waitForVaultReconciliation()
            await services.processPendingMutations()
#endif
        }
        return true
    }
}

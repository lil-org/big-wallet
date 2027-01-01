import WalletDomain
import WalletAuthority
// ∅ 2026 lil org

import SwiftUI

let screenshotMode = false

@main
struct Big_Wallet_visionOSApp: App {
    
    private let services: ApplicationServices?

    init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            services = nil
        } else {
            let services = ApplicationServices()
            self.services = services
            _ = services.sceneRegistry
        }
    }

    var body: some Scene {
        WindowGroup {
            if let services { WalletSceneView(services: services) }
            else { Color.clear }
        }
        .defaultSize(CGSize(width: 420, height: 555))

    }
}

private struct WalletSceneView: View {
    @Environment(\.scenePhase) private var scenePhase
    let services: ApplicationServices

    var body: some View {
        WalletRootControllerWrapper(services: services)
            .task {
                await services.wallets.start()
                guard !Task.isCancelled else { return }
                let backgroundTask = ApprovalBackgroundActivity.make(using: .shared)
                await services.startVaultReconciliation(
                    backgroundTask: backgroundTask,
                    protectedDataDidBecomeAvailable: UIApplication.protectedDataDidBecomeAvailableNotification
                )
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                services.access.validateCurrentAccess()
                await services.wallets.reloadForForeground()
                guard !Task.isCancelled else { return }
                await services.requests.performMaintenance()
            }
    }
}

private struct WalletRootControllerWrapper: UIViewControllerRepresentable {
    let services: ApplicationServices

    func makeUIViewController(context: Context) -> MobileWalletRootViewController {
        services.makeWalletRoot()
    }

    func updateUIViewController(_ uiViewController: MobileWalletRootViewController, context: Context) {}
}

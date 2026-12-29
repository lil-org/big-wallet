import Foundation
import WalletDomain
import WalletAuthority
import WalletFlows
import WalletNetworking

@MainActor
final class ApplicationServices {
    static let shared = ApplicationServices()

    private let runtime: AuthorityRuntime
#if BW_SAFARI_VM_TESTING
    let prices = PriceService(fetchPrices: { ["ETH": 2_000] })
#else
    lazy var prices = PriceService(urlSession: WalletHTTPSession.make())
#endif
#if os(macOS)
    let ethereum: EthereumTransactionPreparation
    let runtimeIdentityDirectoryURL: URL?
#endif
    var wallets: WalletsManager { runtime.wallets }
    var metadata: WalletsMetadataService { runtime.metadata }
    var credentials: WalletCredentials { runtime.credentials }
    var requests: ExtensionBridge { runtime.requests }
    var networks: NetworkResolver { runtime.networks }
    var messages: AuthorityMessages { runtime.messages }
    lazy var access = WalletAccessController(credentials: credentials)

    private init() {
        let configuration = RuntimeResources.configuration()
#if BW_SAFARI_VM_TESTING
        let fixtures = SafariVMFixtures.shared
        let services = SafariVMApplicationServices.make(configuration: configuration)
        runtime = services.runtime
#if os(macOS)
        ethereum = services.ethereum
        runtimeIdentityDirectoryURL = fixtures.isLocal
            ? fixtures.root.appendingPathComponent("native-runtime-identities-v1", isDirectory: true)
            : AmbientRuntimeIdentity.defaultDirectoryURL
#endif
#else
#if os(macOS)
        let authorization = AlchemyJWTProvider.live(bundle: .main, containerURL: configuration.storage.containerURL)
        runtimeIdentityDirectoryURL = AmbientRuntimeIdentity.defaultDirectoryURL
        let ethereumSession = WalletHTTPSession.make()
        let reads = EthereumRPC(urlSession: ethereumSession, authorizationProvider: authorization)
        let submission = EthereumSubmissionRPC(urlSession: ethereumSession, authorizationProvider: authorization)
        ethereum = EthereumTransactionPreparation(rpc: reads)
        let solana = SolanaRPCClient(urlSession: WalletHTTPSession.make(), authorizationProvider: authorization,
            messages: .init(failedToSend: Strings.failedToSend, blockhashNotFound: Strings.solanaBlockhashNotFound))
        runtime = AuthorityRuntime.live(configuration: configuration,
            solanaEndpoints: SolanaRPCClient.RPCConfiguration.bundled,
            broadcaster: SignedBroadcastClient(ethereum: EthereumBroadcastClient(rpc: submission), solana: solana))
#else
        runtime = AuthorityRuntime.live(configuration: configuration)
#endif
#endif
    }

    func invalidateNetworkCache() { runtime.invalidateNetworkCache() }
    func rename(_ wallet: WalletSnapshot, account: WalletAccount?, to name: String, access: WalletAccessSession) async throws {
        try await runtime.rename(wallet, account: account, to: name, access: access)
    }

    func prepareCustomNetworkRecovery(access: WalletAccessSession) async throws -> CustomNetworkRecovery? {
        try await runtime.prepareCustomNetworkRecovery(access: access)
    }

    func recoverCustomNetworks(_ recovery: CustomNetworkRecovery, access: WalletAccessSession) async throws {
        try await runtime.recoverCustomNetworks(recovery, access: access)
    }

#if os(macOS)
    func makeNativeApprovalCoordinator(handle: RequestHandle, nativeDeliveryNonce: NativeDeliveryNonce) -> NativeApprovalCoordinator {
        NativeApprovalCoordinator(authority: runtime.makeNativeApprovalAuthority(handle: handle, nativeDeliveryNonce: nativeDeliveryNonce))
    }
#else
    func startVaultReconciliation(backgroundTask: @escaping AuthorityRuntime.BackgroundTask,
                                  protectedDataDidBecomeAvailable: Notification.Name) async {
        await runtime.startVaultReconciliation(backgroundTask: backgroundTask, protectedDataDidBecomeAvailable: protectedDataDidBecomeAvailable)
    }

    func waitForVaultReconciliation() async { await runtime.waitForVaultReconciliation() }

#if BW_SAFARI_VM_TESTING
    func invalidateVaultForTesting() async throws { try await SafariVMApplicationServices.invalidateVault(runtime) }
#endif
#endif
}

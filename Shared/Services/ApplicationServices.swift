import Foundation
import WalletDomain
import WalletAuthority
import WalletFlows
import WalletNetworking

@MainActor
final class ApplicationServices {
    private let runtime: AuthorityRuntime
#if BW_SAFARI_VM_TESTING
    private let mutations = SafariVMMutations()
    func processPendingMutations() async { await mutations.processPending(using: self) }
#endif
#if os(macOS)
#if BW_SAFARI_VM_TESTING
    private let prices = PriceService(fetchPrices: { ["ETH": 2_000] })
#else
    private lazy var prices = PriceService(urlSession: WalletHTTPSession.make())
#endif
    private let ethereum: EthereumTransactionPreparation
    let runtimeIdentityDirectoryURL: URL?
#endif
    var wallets: WalletsManager { runtime.wallets }
    var credentials: WalletCredentials { runtime.credentials }
    var requests: ExtensionBridge { runtime.requests }
    private(set) lazy var access = WalletAccessController(credentials: credentials)

    init() {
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

#if BW_SAFARI_VM_TESTING
    func invalidateNetworkCache() { runtime.invalidateNetworkCache() }
#endif

    private var accountNames: AccountNames {
        AccountNames(wallet: runtime.metadata.getWalletName, account: runtime.metadata.getAccountName)
    }

    private var walletList: WalletListServices {
        WalletListServices(wallets: wallets, names: accountNames, rename: runtime.rename,
                           prepareRecovery: runtime.prepareCustomNetworkRecovery, recover: runtime.recoverCustomNetworks)
    }

#if os(macOS)
    func makeAgent() -> Agent {
        let transactions = ApproveTransactionViewController.Services(operations: ethereum.makePreparationOperations(),
            getBalance: ethereum.getBalance, prices: prices)
        var approvals = Agent.ApprovalServices(wallets: wallets, names: accountNames, networks: Networks(resolver: runtime.networks),
                                               transactions: transactions, messages: runtime.messages)
#if BW_SAFARI_VM_TESTING
        approvals.observeRetirement = { [requests] handle, identifier in
            SafariVMFixtures.shared.observeApprovalRetirement(handle: handle, windowIdentifier: identifier, bridge: requests)
        }
#endif
        return Agent(credentialDependencies: .init(access: access), walletList: walletList, approvalServices: approvals,
                     makeApprovalCoordinator: { [runtime] handle, nonce in
                         NativeApprovalCoordinator(authority: runtime.makeNativeApprovalAuthority(handle: handle, nativeDeliveryNonce: nonce))
                     })
    }
#else
    private(set) lazy var sceneRegistry = MobileWalletSceneRegistry(access: access)

    func makeWalletRoot() -> MobileWalletRootViewController {
        MobileWalletRootViewController(access: access, registerWindow: sceneRegistry.register, makeAccounts: { [walletList] access in
            AccountsListViewController(access: NativeWalletAccess(access), services: walletList).inNavigationController
        })
    }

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

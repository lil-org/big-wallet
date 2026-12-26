import Foundation
import WalletDomain

public struct AuthorityStorageConfiguration: Sendable {
    public let containerURL: URL?

    public init(containerURL: URL?) {
        self.containerURL = containerURL
    }

    public static var application: AuthorityStorageConfiguration {
        AuthorityStorageConfiguration(containerURL: SharedDefaults.containerURL)
    }
}

@MainActor
struct WalletManagementServices {
    struct Dependencies {
        var makeKeychain: @MainActor () -> Keychain = { Keychain() }
        var makeMetadata: @MainActor () -> WalletsMetadataService = { .live() }
        var notifications: WalletStoreChangeNotifications = .live
        var credentialAuthentication: WalletCredentialAuthentication?
#if os(iOS) || os(visionOS)
        var makeVault: @MainActor (AuthorityRuntimeConfiguration, AuthorityComposition.Dependencies) -> SafariApprovalVault = {
            SafariApprovalVault(fileURL: $0.storage.containerURL?.appendingPathComponent("SafariApprovalVault.v1"),
                clock: $1.clock, hooks: $1.hooks)
        }
        var makeIntegrityKeyStore: @MainActor () -> any SafariApprovalIntegrityKeyStoring = { SafariApprovalIntegrityKeychainStore() }
        var vaultHostDefaults: any SharedPreferenceStorage = UserDefaultsPreferenceStorage.standard
#endif
    }

    let wallets: WalletsManager
    let credentials: WalletCredentials
    let metadata: WalletsMetadataService
    let authorityID: UUID
#if os(iOS) || os(visionOS)
    let vaultHost: SafariApprovalVaultHost
#endif

    init(composition: AuthorityComposition, dependencies: Dependencies) {
        let authorityID = UUID()
        self.authorityID = authorityID
        let keychain = dependencies.makeKeychain()
        let metadata = dependencies.makeMetadata()
        self.metadata = metadata
        let wallets = WalletsManager(keychain: keychain,
            walletSourceMutator: composition.store, notifications: dependencies.notifications,
            metadata: metadata,
            authorityID: authorityID, clock: composition.dependencies.monotonicClock)
        self.wallets = wallets
#if os(iOS) || os(visionOS)
        let vault = dependencies.makeVault(composition.configuration, composition.dependencies)
        composition.accountAvailability.bind(WalletAccountAvailability.vault(vault))
        let vaultHost = SafariApprovalVaultHost(vault: vault, defaults: dependencies.vaultHostDefaults,
            integrityKeyStore: dependencies.makeIntegrityKeyStore(), sourceSnapshot: wallets.makeSafariApprovalSourceReader())
        self.vaultHost = vaultHost
        wallets.approvalVaultHost = vaultHost
        credentials = WalletCredentials(keychain: keychain, messages: composition.configuration.messages,
            authorityID: authorityID, vaultHost: vaultHost, authentication: dependencies.credentialAuthentication,
            accessClock: composition.dependencies.monotonicClock, postCreation: dependencies.notifications.postMutation)
#else
        composition.accountAvailability.bind(WalletAccountAvailability.keychain(keychain, observing: wallets.repository.validity))
        credentials = WalletCredentials(keychain: keychain, messages: composition.configuration.messages,
            authorityID: authorityID, authentication: dependencies.credentialAuthentication,
            accessClock: composition.dependencies.monotonicClock, postCreation: dependencies.notifications.postMutation)
#endif
    }
}

@MainActor
@available(iOSApplicationExtension, unavailable)
@available(macOSApplicationExtension, unavailable)
@available(visionOSApplicationExtension, unavailable)
public final class AuthorityRuntime {
    public let wallets: WalletsManager
    public let credentials: WalletCredentials
    public let requests: ExtensionBridge
    public let networks: NetworkResolver
    public let messages: AuthorityMessages
    public let metadata: WalletsMetadataService
    private nonisolated let invalidateCache: @Sendable () -> Void
    private let networkRecovery: CustomNetworkRecoveryOperations
    private let requestStore: ExtensionRequestFileStore
#if os(macOS)
    private let nativeApprovals: ApplicationNativeApprovals
#else
    private let vaultHost: SafariApprovalVaultHost
#endif

#if os(macOS)
    public static func live(configuration: AuthorityRuntimeConfiguration,
                            solanaEndpoints: any SolanaEndpointResolving,
                            broadcaster: any SignedTransactionBroadcasting) -> AuthorityRuntime {
        AuthorityRuntime(composition: .init(configuration: configuration), management: .init(),
            solanaEndpoints: solanaEndpoints, broadcaster: broadcaster)
    }

    init(composition: AuthorityComposition, management: WalletManagementServices.Dependencies,
         solanaEndpoints: any SolanaEndpointResolving, broadcaster: any SignedTransactionBroadcasting) {
        let management = WalletManagementServices(composition: composition, dependencies: management)
        wallets = management.wallets
        credentials = management.credentials
        metadata = management.metadata
        requests = composition.requests
        networks = composition.networks
        messages = composition.configuration.messages
        invalidateCache = composition.dependencies.invalidateCache
        networkRecovery = composition.dependencies.networkRecovery
        requestStore = composition.store
        nativeApprovals = ApplicationNativeApprovals(composition: composition, management: management,
            solanaEndpoints: solanaEndpoints, broadcaster: broadcaster)
    }

    public func makeNativeApprovalAuthority(handle: RequestHandle, nativeDeliveryNonce: NativeDeliveryNonce) -> NativeApprovalAuthority {
        nativeApprovals.makeAuthority(handle: handle, nativeDeliveryNonce: nativeDeliveryNonce)
    }
#else
    public static func live(configuration: AuthorityRuntimeConfiguration) -> AuthorityRuntime {
        AuthorityRuntime(composition: .init(configuration: configuration), management: .init())
    }

    init(composition: AuthorityComposition, management: WalletManagementServices.Dependencies) {
        let management = WalletManagementServices(composition: composition, dependencies: management)
        wallets = management.wallets
        credentials = management.credentials
        metadata = management.metadata
        requests = composition.requests
        networks = composition.networks
        messages = composition.configuration.messages
        invalidateCache = composition.dependencies.invalidateCache
        networkRecovery = composition.dependencies.networkRecovery
        requestStore = composition.store
        vaultHost = management.vaultHost
    }
#endif

    nonisolated public func invalidateNetworkCache() { invalidateCache() }

    public func rename(_ wallet: WalletSnapshot, account: WalletAccount? = nil, to name: String, access: WalletAccessSession) async throws {
        try await wallets.rename(wallet, account: account, to: name, access: access)
    }

    public func prepareCustomNetworkRecovery(access: WalletAccessSession) async throws -> CustomNetworkRecovery? {
        try await Self.prepareCustomNetworkRecovery(operations: networkRecovery, credentials: credentials, access: access)
    }

    public func recoverCustomNetworks(_ recovery: CustomNetworkRecovery, access: WalletAccessSession) async throws {
        try await Self.recoverCustomNetworks(recovery, operations: networkRecovery, store: requestStore,
                                             credentials: credentials, access: access)
    }

    @concurrent nonisolated private static func prepareCustomNetworkRecovery(
        operations: CustomNetworkRecoveryOperations, credentials: WalletCredentials, access: WalletAccessSession
    ) async throws -> CustomNetworkRecovery? {
        let validate: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard credentials.validateAccess(access) else { throw WalletCredentialError.authorizationUnavailable }
            try Task.checkCancellation()
        }
        try validate()
        return try operations.prepare(validate)
    }

    @concurrent nonisolated private static func recoverCustomNetworks(
        _ recovery: CustomNetworkRecovery, operations: CustomNetworkRecoveryOperations,
        store: ExtensionRequestFileStore,
        credentials: WalletCredentials, access: WalletAccessSession
    ) async throws {
        let validate: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard credentials.validateAccess(access) else { throw WalletCredentialError.authorizationUnavailable }
            try Task.checkCancellation()
        }
        try validate()
        try store.performCustomNetworkRecovery { beforeReset in
            try operations.recover(recovery, validate, beforeReset)
        }
    }

#if os(iOS) || os(visionOS)
    public typealias BackgroundTask = @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

    public func startVaultReconciliation(backgroundTask: @escaping BackgroundTask,
                                         protectedDataDidBecomeAvailable: Notification.Name) async {
        await vaultHost.start(backgroundTask: backgroundTask, protectedDataDidBecomeAvailable: protectedDataDidBecomeAvailable)
    }

    public func reconcileVault() async { await vaultHost.reconcile() }
    public func waitForVaultReconciliation() async { await vaultHost.waitForReconciliation() }

    func invalidateVaultForTesting() async throws {
        try await vaultHost.performSourceMutation { invalidate in try invalidate() }
        await vaultHost.waitForReconciliation()
    }
#endif
}

#if os(macOS)
@MainActor
private final class ApplicationNativeApprovals {
    private final class Reference {
        weak var value: NativeApprovalAuthority?
        init(_ value: NativeApprovalAuthority) { self.value = value }
    }

    private var authorities = [ApprovalRouteKey: Reference]()
    private let composition: AuthorityComposition
    private let management: WalletManagementServices
    private let processor: DappRequestProcessor
    private let finalizer: NativeApprovalFinalizer

    init(composition: AuthorityComposition, management: WalletManagementServices,
         solanaEndpoints: any SolanaEndpointResolving, broadcaster: any SignedTransactionBroadcasting) {
        self.composition = composition
        self.management = management
        let processor = composition.makeRequestProcessor(solanaEndpoints: solanaEndpoints)
        self.processor = processor
        let wallets = management.wallets
        let clock = composition.dependencies.clock
        finalizer = NativeApprovalFinalizer(store: composition.requests,
            executionEnvironment: .init(requestProcessor: processor, broadcaster: broadcaster,
                hooks: composition.dependencies.hooks, clock: clock),
            refreshWalletCatalog: {
                guard await wallets.start() else { return nil }
                return wallets.reviewCatalog()
            },
            makeSigningPreparation: { WalletSigningPreparation.fromSource(scope: $0, walletsManager: wallets, clock: clock) },
            networkResolver: composition.resolveApprovalNetwork,
            customDefinitionResult: composition.compareCustomNetwork)
    }

    func makeAuthority(handle: RequestHandle, nativeDeliveryNonce: NativeDeliveryNonce) -> NativeApprovalAuthority {
        authorities = authorities.filter { $0.value.value != nil }
        let key = ApprovalRouteKey(handle: handle, nativeDeliveryNonce: nativeDeliveryNonce)
        if let current = authorities[key]?.value { return current }
        let authority = NativeApprovalAuthority(handle: handle, nativeDeliveryNonce: nativeDeliveryNonce,
            store: composition.requests,
            environment: .live(processor: processor, wallets: management.wallets, finalizer: finalizer,
                messages: composition.configuration.messages, authorityID: management.authorityID,
                timing: .live(now: composition.dependencies.clock, monotonicClock: composition.dependencies.monotonicClock),
                hooks: composition.dependencies.hooks))
        authorities[key] = Reference(authority)
        return authority
    }
}
#endif

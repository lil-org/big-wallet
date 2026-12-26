import Foundation
import WalletDomain

public struct AuthorityRuntimeConfiguration: Sendable {
    public let catalog: NetworkCatalog?
    public let catalogOwnedChainIds: Set<Int>
    public let decodedChainIds: Set<Int>
    public let storage: AuthorityStorageConfiguration
    public let messages: AuthorityMessages

    public init(catalog: NetworkCatalog?, catalogOwnedChainIds: Set<Int>, decodedChainIds: Set<Int> = [],
                storage: AuthorityStorageConfiguration, messages: AuthorityMessages) {
        self.catalog = catalog
        self.catalogOwnedChainIds = catalogOwnedChainIds
        self.decodedChainIds = decodedChainIds
        self.storage = storage
        self.messages = messages
    }
}

@MainActor
struct AuthorityComposition {
    struct Dependencies: Sendable {
        var catalogURLBuilder: @Sendable (NetworkCatalogRecord) -> URL? = { $0.rpcURL() }
        var customSnapshot: @Sendable () -> CustomNetworkSnapshot = { CustomNetworkCache.shared.snapshot() }
        var routingCustomSnapshot: @Sendable () -> CustomNetworkSnapshot? = { CustomNetworkCache.shared.routingSnapshot() }
        var freshCustomSnapshot: (@Sendable () -> CustomNetworkSnapshotLoadResult)?
        var freshCustomSnapshotAsync: (@Sendable () async -> CustomNetworkSnapshotLoadResult)?
        var definitionResult: @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult = Self.customDefinitionResult
        var insertNetwork: @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult = SharedDefaults.insertNetwork
        var acquireCustomNetwork: WalletAccountAvailability.AcquireNetwork = SharedDefaults.acquireCustomNetwork
        var networkRecovery = CustomNetworkRecoveryOperations()
        var invalidateCache: @Sendable () -> Void = { CustomNetworkCache.shared.invalidate() }
        var fileIO: ExtensionRequestStoreFiles.IO?
        var clock: @Sendable () -> Date = Date.init
        var monotonicClock: @Sendable () -> ContinuousClock.Instant = { .now }
        var hooks: AuthorityExecutionHooks = .none

        private static func customDefinitionResult(_ network: EthereumNetworkFromDapp) -> CustomNetworkInsertionResult {
            customDefinitionResult(network, in: CustomNetworkCache.shared.routingSnapshot())
        }

        fileprivate static func customDefinitionResult(
            _ network: EthereumNetworkFromDapp, in snapshot: CustomNetworkSnapshot?
        ) -> CustomNetworkInsertionResult {
            guard let chainID = Int(hexString: network.chainId),
                  let entry = snapshot?.entriesByChainId[chainID] else { return .unavailable }
            let urls = CustomNetworkDefinition.requestedRPCURLs(for: network)
            guard !urls.isEmpty else { return .unavailable }
            return urls.contains {
                CustomNetworkDefinition.matches(requested: network, requestedRPCURL: $0, existing: entry.definition, existingRPCURL: entry.rpcURL)
            } ? .matching : .conflict
        }
    }

    let configuration: AuthorityRuntimeConfiguration
    let dependencies: Dependencies
    let networks: NetworkResolver
    let store: ExtensionRequestFileStore
    let requests: ExtensionBridge
    let accountAvailability = WalletAccountAvailability()

    init(configuration: AuthorityRuntimeConfiguration, dependencies: Dependencies = .init()) {
        self.configuration = configuration
        self.dependencies = dependencies
        let networks = NetworkResolver(
            catalog: configuration.catalog, catalogOwnedChainIds: configuration.catalogOwnedChainIds,
            decodedChainIds: configuration.decodedChainIds, catalogURLBuilder: dependencies.catalogURLBuilder,
            customSnapshot: dependencies.customSnapshot, routingCustomSnapshot: dependencies.routingCustomSnapshot,
            freshCustomSnapshot: dependencies.freshCustomSnapshot ?? { CustomNetworkCache.shared.refreshSnapshot() }
        )
        self.networks = networks
        let definitionResult = dependencies.definitionResult
        let routingSnapshot = dependencies.routingCustomSnapshot
        let insertNetwork = dependencies.insertNetwork
        let acquireCustomNetwork = dependencies.acquireCustomNetwork
        let store = ExtensionRequestFileStore(containerURL: configuration.storage.containerURL, dependencies: .init(
            messages: configuration.messages, clock: dependencies.clock, monotonicClock: dependencies.monotonicClock,
            fileIO: dependencies.fileIO,
            accountAvailability: accountAvailability.acquire,
            catalogOwnedChainIds: networks.catalogOwnedChainIds,
            customNetworkArchiveWasCleared: dependencies.networkRecovery.archiveWasCleared,
            customNetworksDidReset: { [invalidate = dependencies.invalidateCache] in
                invalidate()
                CustomNetworkChangeNotification.post()
            },
            networkAvailability: { reviewed throws(WalletAccountAvailability.AcquisitionError) in
                switch networks.catalogResolution(chainId: reviewed.chainId) {
                case .resolved(let current):
                    return WalletAccountAvailabilityLease(validate: { current.network.hasSameRoute(as: reviewed) })
                case .catalogOwnedButUnavailable: return nil
                case .unknown: return try acquireCustomNetwork(reviewed)
                }
            },
            ethereumNetworkResolver: networks.approvalResolution,
            completeChainAddition: { permit in
                EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: networks.catalogResolution,
                    insertNetwork: insertNetwork
                )
            },
            resolveImmediate: { resolution, request in
                if case .ethereumChain(let chainID) = resolution, let target = Int(hexString: chainID),
                   case .unknown = networks.catalogResolution(chainId: target) {
                    guard let snapshot = routingSnapshot() else {
                        throw ExtensionRequestFileStore.ImmediateResolutionError.unavailable
                    }
                    return resolution.response(for: request, networkResolver: { chainID in
                        snapshot.entriesByChainId[chainID].map { .resolved($0.resolvedNetwork) } ?? .unknown
                    }, customDefinitionResult: { Dependencies.customDefinitionResult($0, in: snapshot) })
                }
                return resolution.response(for: request, networkResolver: networks.resolution, customDefinitionResult: definitionResult)
            }
        ))
        self.store = store
        requests = ExtensionBridge(store: store, hooks: dependencies.hooks)
    }

    func makeRequestProcessor(solanaEndpoints: any SolanaEndpointResolving) -> DappRequestProcessor {
        DappRequestProcessor(ethereumNetworkResolver: resolveApprovalNetwork,
            selectionNetworkResolver: networks.network, customDefinitionResult: dependencies.definitionResult,
            solanaEndpoints: solanaEndpoints, solanaSummaryLabels: .init(
                rawTransactionWarning: configuration.messages[.rawSolanaTransactionWarning],
                data: configuration.messages[.data]))
    }

    @concurrent nonisolated func resolveApprovalNetwork(_ chainID: Int) async -> ApprovalNetworkResolution {
        guard !Task.isCancelled else { return .unavailable }
        switch networks.catalogResolution(chainId: chainID) {
        case .resolved(let network): return .resolved(network)
        case .catalogOwnedButUnavailable: return .catalogOwnedButUnavailable
        case .unknown: break
        }
        let snapshot: CustomNetworkSnapshotLoadResult
        if let refresh = dependencies.freshCustomSnapshotAsync {
            snapshot = await refresh()
        } else if let refresh = dependencies.freshCustomSnapshot {
            snapshot = refresh()
        } else {
            snapshot = await CustomNetworkCache.shared.refreshSnapshotWhenAvailable()
        }
        let resolution = networks.approvalResolution(chainId: chainID, freshCustomSnapshot: { snapshot })
        return Task.isCancelled ? .unavailable : resolution
    }

    @concurrent nonisolated func compareCustomNetwork(_ network: EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult {
        guard !Task.isCancelled else { return .unavailable }
        let result = dependencies.definitionResult(network)
        return Task.isCancelled ? .unavailable : result
    }

    @concurrent nonisolated func loadPopupNetworkCatalog() async -> PopupNetworkCatalog? {
        guard !Task.isCancelled else { return nil }
        let snapshot = networks.allNetworks
        let bundledIDs = Set(networks.bundledNetworks.map(\.chainId))
        guard !Task.isCancelled else { return nil }
        return PopupNetworkCatalog(networks: snapshot,
            customNetworkIDs: Set(snapshot.map(\.chainId)).subtracting(bundledIDs))
    }
}

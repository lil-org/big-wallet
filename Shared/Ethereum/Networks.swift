import WalletDomain

@MainActor
struct Networks {
    let allBundled: [EthereumNetwork]
    let pinned: [EthereumNetwork]
    let mainnets: [EthereumNetwork]
    let testnets: [EthereumNetwork]
    let loadCustom: @Sendable () async -> [EthereumNetwork]?

    init(resolver: NetworkResolver) {
        let bundled = resolver.bundledNetworks
        let pinnedIDs = [1, 7777777, 10, 8453, 42161]
        allBundled = bundled
        pinned = pinnedIDs.compactMap { id in bundled.first { $0.chainId == id } }
        mainnets = bundled.filter { !$0.isTestnet && !pinnedIDs.contains($0.chainId) }
        testnets = bundled.filter(\.isTestnet)
        loadCustom = resolver.loadCustomNetworksForSelection
    }
}

import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

@MainActor
struct Networks {
    
    private static let pinnedIds = [1, 7777777, 10, 8453, 42161]
    static let allBundled = ApplicationServices.shared.networks.bundledNetworks
    
    static let pinned: [EthereumNetwork] = pinnedIds.compactMap { id in
        allBundled.first { $0.chainId == id }
    }
    
    static let mainnets: [EthereumNetwork] = {
        let excluded = Set(pinnedIds)
        return allBundled.filter { !$0.isTestnet && !excluded.contains($0.chainId) }
    }()
    
    static let testnets: [EthereumNetwork] = {
        return allBundled.filter { $0.isTestnet }
    }()
    
}

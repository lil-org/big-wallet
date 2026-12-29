import WalletDomain
import WalletNetworking

func forbidden(rpc: any EthereumSubmissionRPCClient, endpoint: EthereumRPCEndpoint, address: String) async throws {
    _ = try await rpc.fetchNonce(endpoint: endpoint, for: address)
}

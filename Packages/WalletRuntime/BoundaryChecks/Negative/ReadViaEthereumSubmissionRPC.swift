import WalletDomain
import WalletNetworking

func forbidden(rpc: EthereumSubmissionRPC, endpoint: EthereumRPCEndpoint, address: String) async throws {
    _ = try await rpc.fetchNonce(endpoint: endpoint, for: address)
}

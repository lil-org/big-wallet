import WalletDomain
import WalletNetworking

func forbidden(rpc: any EthereumReadRPCClient, endpoint: EthereumRPCEndpoint, signedTransaction: String) async throws {
    _ = try await rpc.sendRawTransaction(endpoint: endpoint, signedTxData: signedTransaction)
}

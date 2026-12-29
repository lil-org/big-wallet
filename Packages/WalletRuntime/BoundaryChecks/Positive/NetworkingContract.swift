import Foundation
import WalletDomain
import WalletNetworking

func ethereumRPCContract(session: URLSession, authorization: any AlchemyAuthorizationProviding,
    endpoint: EthereumRPCEndpoint, address: String, signedTransaction: String) async throws {
    let reads: any EthereumReadRPCClient = EthereumRPC(urlSession: session, authorizationProvider: authorization)
    let submissions: any EthereumSubmissionRPCClient = EthereumSubmissionRPC(urlSession: session, authorizationProvider: authorization)
    _ = EthereumTransactionPreparation(rpc: reads)
    _ = EthereumBroadcastClient(rpc: submissions)
    _ = try await reads.fetchNonce(endpoint: endpoint, for: address)
    _ = try await submissions.sendRawTransaction(endpoint: endpoint, signedTxData: signedTransaction)
}

func networkingContract(preparation: EthereumTransactionPreparation, endpoint: EthereumRPCEndpoint,
    request: ValidatedRPCRequest, client: SafariRPCClient, scope: RPCScope,
    forwarder: any PublicRPCForwarding) async -> SafariRPCService.Statistics {
    _ = preparation.makePreparationOperations()
    _ = endpoint.url
    _ = request.id
    _ = client
    _ = scope
    _ = await forwarder.forward(id: request.id, chainId: "0x1", body: "{}", scope: scope, onAdmissionDecision: {})
    _ = await forwarder.forward(id: request.id, chainId: "0x1", body: "{}", scope: scope)
    let service = SafariRPCService()
    return await service.statistics
}

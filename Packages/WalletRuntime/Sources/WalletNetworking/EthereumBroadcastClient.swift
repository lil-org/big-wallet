import Foundation
import WalletDomain

public struct EthereumBroadcastClient: Sendable {
    private let rpc: any EthereumSubmissionRPCClient

    public init(rpc: any EthereumSubmissionRPCClient) { self.rpc = rpc }

    public func sendSignedTransaction(_ signedTransaction: String, network: EthereumNetwork) async throws -> String {
        guard !Task.isCancelled else { throw EthereumSendFailure.rpc(.notSubmitted) }
        do {
            return try await rpc.sendRawTransaction(endpoint: network.rpcEndpoint, signedTxData: signedTransaction)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EthereumRPCError {
            throw EthereumSendFailure.rpc(error)
        } catch {
            try Task.checkCancellation()
            throw EthereumSendFailure.transport
        }
    }

}

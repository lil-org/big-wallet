import Foundation
import WalletDomain

public protocol EthereumSubmissionRPCClient: Sendable {
    func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String
}

public struct EthereumSubmissionRPC: EthereumSubmissionRPCClient {
    private let transport: EthereumRPCTransport

    public init(
        urlSession: URLSession = WalletHTTPSession.make(),
        authorizationProvider: any AlchemyAuthorizationProviding,
        authorizeRequest: @escaping @Sendable (inout URLRequest) throws -> Void = { _ in }
    ) {
        transport = EthereumRPCTransport(urlSession: urlSession, authorizationProvider: authorizationProvider,
                                         authorizeRequest: authorizeRequest)
    }

    @concurrent
    public func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String {
        guard !Task.isCancelled, endpoint.url.scheme != nil else { throw EthereumRPCError.notSubmitted }
        let credentials = transport.authorization(for: endpoint)
        let authorization: AlchemyAuthorization?
        let request: URLRequest
        do {
            let body = try EthereumRPCTransport.body(method: "eth_sendRawTransaction", params: [signedTxData])
            try Task.checkCancellation()
            authorization = try await credentials.acquireForEthereum()
            try Task.checkCancellation()
            request = try transport.request(for: endpoint, body: body, authorization: authorization)
        } catch {
            throw EthereumRPCError.notSubmitted
        }

        let transfer = HTTPResponseTransfer(policy: .nativeRPC, timing: .live)
        let receipt: HTTPTransportResponse
        do {
            receipt = try await transfer.response(for: request, session: transport.urlSession, receiptGrace: .seconds(30))
        } catch {
            throw transfer.wasDispatched ? error : EthereumRPCError.notSubmitted
        }
        guard transfer.wasDispatched else { throw EthereumRPCError.notSubmitted }
        guard let response = receipt.response as? HTTPURLResponse else { throw EthereumRPCError.unknown }
        if response.statusCode == 401, let authorization {
            await credentials.invalidate(afterUnauthorized: authorization)
        }
        guard receipt.error == nil, let data = receipt.data else { throw EthereumRPCError.unknown }

        // A receipt can still settle the nonce after the caller times out.
        return try await Task<String, Error> {
            guard let decoded = try? NativeRPCResponseDecoder.decode(EthereumRPCResponse<String>.self, from: data,
                                                                     expectedID: EthereumRPCTransport.requestID)
            else { throw EthereumRPCError.unknown }
            if let result = decoded.result { return result }
            guard let failure = decoded.error else { throw EthereumRPCError.unknown }
            throw failure.rpcError(in: data)
        }.value
    }
}

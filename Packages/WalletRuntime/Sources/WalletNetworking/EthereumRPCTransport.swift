import Foundation
import WalletDomain

struct EthereumRPCTransport: Sendable {
    static let requestID = 1

    let urlSession: URLSession
    let authorizationProvider: any AlchemyAuthorizationProviding
    let authorizeRequest: @Sendable (inout URLRequest) throws -> Void

    static func body(method: String, params: [Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": requestID, "method": method, "params": params])
    }

    func authorization(for endpoint: EthereumRPCEndpoint) -> RPCRequestAuthorization {
        RPCRequestAuthorization(url: endpoint.url, allowsAlchemyAuthorization: endpoint.allowsAlchemyAuthorization,
                                provider: authorizationProvider)
    }

    func request(for endpoint: EthereumRPCEndpoint, body: Data, authorization: AlchemyAuthorization?) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url)
        try authorizeRequest(&request)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        authorization?.apply(to: &request)
        return request
    }
}

struct EthereumRPCResponse<Value: Decodable & Sendable>: Decodable, Sendable {
    let result: Value?
    let error: Failure?

    struct Failure: Decodable, Sendable {
        let code: Int
        let message: String

        func rpcError(in responseData: Data?) -> EthereumRPCError {
            .serverError(code, message, dataJSON: errorDataJSON(from: responseData))
        }

        private func errorDataJSON(from responseData: Data?) -> String? {
            guard let responseData,
                  let response = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
                  let error = response["error"] as? [String: Any], let value = error["data"],
                  let encoded = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
            else { return nil }
            return String(data: encoded, encoding: .utf8)
        }
    }
}

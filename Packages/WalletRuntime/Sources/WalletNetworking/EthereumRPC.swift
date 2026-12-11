// ∅ 2026 lil org

import Foundation
import WalletDomain

public protocol EthereumFeeRPCClient: Sendable {
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String
    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint,
        blockCount: UInt,
        newestBlock: String,
        rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory
    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String
}

public extension EthereumFeeRPCClient {
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        throw EthereumRPCError.serverError(-32_601, "eth_chainId is not implemented by this client")
    }

    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint,
        blockCount: UInt,
        rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        try await fetchFeeHistory(
            endpoint: endpoint,
            blockCount: blockCount,
            newestBlock: "latest",
            rewardPercentiles: rewardPercentiles
        )
    }

    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint,
        blockCount: UInt,
        newestBlock: String,
        rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        throw EthereumRPCError.serverError(-32_601, "eth_feeHistory is not implemented by this client")
    }

    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        throw EthereumRPCError.serverError(-32_601, "eth_maxPriorityFeePerGas is not implemented by this client")
    }

    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        throw EthereumRPCError.serverError(-32_601, "eth_getBlockByNumber is not implemented by this client")
    }

    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        throw EthereumRPCError.serverError(-32_601, "eth_gasPrice is not implemented by this client")
    }
}

public protocol EthereumRPCClient: EthereumFeeRPCClient {
    func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String
    func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String
    func estimateGas(network: EthereumNetwork, transaction: Transaction) async throws -> String
    func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String
}

private struct RPCResponse<ResultValue: Decodable & Sendable>: Decodable, Sendable {
    let result: ResultValue?
    let error: Failure?

    struct Failure: Decodable, Sendable {
        let code: Int
        let message: String
    }
}

public final class EthereumRPC: EthereumRPCClient {
    private static let requestID = 1
    private static let harmonyChainIDs: Set<Int> = [
        1_666_600_000, 1_666_600_001, 1_666_700_000, 1_666_700_001, 1_666_900_000, 1_666_900_001,
    ]

    private enum RetryPolicy: Sendable {
        case transientFailures
        case never

        func shouldRetry(statusCode: Int) -> Bool {
            self == .transientFailures && (statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode))
        }

        func failureBeforeDispatch(_ failure: Error) -> Error {
            self == .never ? EthereumRPCError.notSubmitted : failure
        }

        func checkCancellationBeforeDispatch() throws {
            if Task.isCancelled { throw failureBeforeDispatch(CancellationError()) }
        }
    }

    private let urlSession: URLSession
    private let authorizationProvider: any AlchemyAuthorizationProviding
    private let authorizeRequest: @Sendable (inout URLRequest) throws -> Void
    private let waitForRetry: @Sendable () async throws -> Void

    public init(
        urlSession: URLSession = WalletHTTPSession.make(),
        authorizationProvider: any AlchemyAuthorizationProviding,
        authorizeRequest: @escaping @Sendable (inout URLRequest) throws -> Void = { _ in },
        waitForRetry: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(500))
        }
    ) {
        self.urlSession = urlSession
        self.authorizationProvider = authorizationProvider
        self.waitForRetry = waitForRetry
        self.authorizeRequest = authorizeRequest
    }

    public func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        try await request(
            body: Self.body(method: "eth_chainId", params: []), endpoint: endpoint, retryPolicy: .transientFailures)
    }

    public func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint,
        blockCount: UInt,
        newestBlock: String,
        rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        try await request(
            body: Self.body(
                method: "eth_feeHistory",
                params: [String.hex(blockCount, withPrefix: true), newestBlock, rewardPercentiles]),
            endpoint: endpoint,
            retryPolicy: .transientFailures
        )
    }

    public func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        try await request(
            body: Self.body(method: "eth_maxPriorityFeePerGas", params: []), endpoint: endpoint,
            retryPolicy: .transientFailures)
    }

    public func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        try await request(
            body: Self.body(method: "eth_getBlockByNumber", params: ["latest", false]), endpoint: endpoint,
            retryPolicy: .transientFailures)
    }

    public func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        try await request(
            body: Self.body(method: "eth_gasPrice", params: []), endpoint: endpoint, retryPolicy: .transientFailures)
    }

    public func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        try await request(
            body: Self.body(method: "eth_getBalance", params: [address, "pending"]), endpoint: endpoint,
            retryPolicy: .transientFailures)
    }

    public func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        try await transactionCount(endpoint: endpoint, address: address, block: "pending")
    }

    private func transactionCount(endpoint: EthereumRPCEndpoint, address: String, block: String) async throws -> String {
        try await request(body: Self.body(method: "eth_getTransactionCount", params: [address, block]), endpoint: endpoint,
                          retryPolicy: .transientFailures)
    }

    public func estimateGas(network: EthereumNetwork, transaction: Transaction) async throws -> String {
        guard let nonce = transaction.nonceValue else {
            throw TransactionPreparationFailure.gasEstimationFailed
        }
        let endpoint = network.rpcEndpoint
        if Self.usesOfficialLatestOnlyRPC(network) {
            return try await estimateGasAtVerifiedLatest(endpoint: endpoint, transaction: transaction, nonce: nonce, defaultIsLatest: true)
        }
        let block: String
        do {
            block = try await gasEstimationBlock(transaction: transaction, nonce: nonce, endpoint: endpoint)
        } catch let error as EthereumRPCError where Self.requiresLatestState(error, requestingPending: false) {
            block = "latest"
        }
        if block == "latest" {
            return try await estimateGasAtVerifiedLatest(endpoint: endpoint, transaction: transaction, nonce: nonce)
        }
        do {
            return try await estimateGas(endpoint: endpoint, transaction: transaction, nonce: nonce, block: block)
        } catch let error as EthereumRPCError {
            if block == "pending", Self.harmonyChainIDs.contains(network.chainId), case .serverError(-32_000, "not implemented", _) = error {
                let confirmed = try await confirmedEstimationBlock(endpoint: endpoint, sender: transaction.from, nonce: nonce)
                return try await estimateGas(endpoint: endpoint, transaction: transaction, nonce: nonce, block: confirmed)
            }
            guard Self.requiresLatestState(error, requestingPending: block == "pending") else { throw error }
            return try await estimateGasAtVerifiedLatest(endpoint: endpoint, transaction: transaction, nonce: nonce)
        }
    }

    private static func usesOfficialLatestOnlyRPC(_ network: EthereumNetwork) -> Bool {
        let url = network.rpcEndpoint.url
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.path == "/evm" || url.path == "/evm/" else { return false }
        switch (network.chainId, url.host?.lowercased()) {
        case (999, "rpc.hyperliquid.xyz"), (998, "rpc.hyperliquid-testnet.xyz"): return true
        default: return false
        }
    }

    private static func requiresLatestState(_ error: EthereumRPCError, requestingPending: Bool) -> Bool {
        guard case .serverError(let code, let message, _) = error, code == -32_000 || code == -32_602 || code == -32_603 else {
            return false
        }
        switch message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "only the latest block is supported": return true
        case "pending state is not available", "pending block is not supported": return requestingPending
        default: return false
        }
    }

    private func estimateGasAtVerifiedLatest(endpoint: EthereumRPCEndpoint, transaction: Transaction, nonce: BigUInt,
                                             defaultIsLatest: Bool = false) async throws -> String {
        try await verifySenderNonce(nonce, endpoint: endpoint, sender: transaction.from, block: "latest")
        return try await estimateGas(endpoint: endpoint, transaction: transaction, nonce: nonce, block: "latest",
                                     defaultIsLatest: defaultIsLatest)
    }

    private func gasEstimationBlock(transaction: Transaction, nonce: BigUInt, endpoint: EthereumRPCEndpoint) async throws -> String {
        if transaction.to.isEmpty {
            return try await confirmedEstimationBlock(endpoint: endpoint, sender: transaction.from, nonce: nonce)
        }
        if transaction.nonceIsAutomatic { return "pending" }
        let pending: BigUInt
        do {
            pending = try await senderNonce(endpoint: endpoint, sender: transaction.from, block: "pending")
        } catch let error as EthereumRPCError where Self.requiresLatestState(error, requestingPending: true) {
            return "latest"
        }
        if nonce < pending {
            return try await confirmedEstimationBlock(endpoint: endpoint, sender: transaction.from, nonce: nonce)
        }
        return "pending"
    }

    private func confirmedEstimationBlock(endpoint: EthereumRPCEndpoint, sender: String, nonce: BigUInt) async throws -> String {
        let head: String = try await request(body: Self.body(method: "eth_blockNumber", params: []),
                                             endpoint: endpoint, retryPolicy: .transientFailures)
        guard let height = EthereumQuantity.parseUInt256(head) else { throw TransactionPreparationFailure.gasEstimationFailed }
        let block = height.toHexString(withPrefix: true)
        try await verifySenderNonce(nonce, endpoint: endpoint, sender: sender, block: block)
        return block
    }

    private func estimateGas(endpoint: EthereumRPCEndpoint, transaction: Transaction, nonce: BigUInt, block: String,
                             defaultIsLatest: Bool = false) async throws -> String {
        let object = Self.estimateGasTransactionObject(for: transaction)
        let gas: String
        do {
            gas = try await request(body: Self.body(method: "eth_estimateGas", params: [object, block]),
                                    endpoint: endpoint, retryPolicy: .transientFailures)
        } catch EthereumRPCError.serverError(-32_600, "fetching the pending header is not supported", _) where block == "pending" {
            return try await estimateGasAtVerifiedLatest(endpoint: endpoint, transaction: transaction, nonce: nonce)
        } catch let error as EthereumRPCError where Self.rejectsGasEstimateBlockArgument(error) {
            guard defaultIsLatest || block == "pending" || (transaction.nonceIsAutomatic && !transaction.to.isEmpty)
            else { throw TransactionPreparationFailure.gasEstimationFailed }
            if !defaultIsLatest { try await verifyDefaultEstimationNonce(nonce, endpoint: endpoint, sender: transaction.from) }
            gas = try await request(body: Self.body(method: "eth_estimateGas", params: [object]),
                                    endpoint: endpoint, retryPolicy: .transientFailures)
            if !defaultIsLatest {
                try await verifyDefaultEstimationNonce(nonce, endpoint: endpoint, sender: transaction.from)
                return gas
            }
        }
        if block != "pending" {
            try await verifySenderNonce(nonce, endpoint: endpoint, sender: transaction.from, block: block)
        } else if !transaction.nonceIsAutomatic {
            guard try await senderNonce(endpoint: endpoint, sender: transaction.from, block: block) <= nonce else {
                throw TransactionPreparationFailure.gasEstimationFailed
            }
        }
        return gas
    }

    private static func rejectsGasEstimateBlockArgument(_ error: EthereumRPCError) -> Bool {
        guard case .serverError(-32_602, let message, _) = error else { return false }
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if detail == "invalid params" { return true }
        let reason = detail.trimmingPrefix(#/invalid (?:params|parameters):\s*/#)
        return reason.hasPrefix("too many arguments") || reason.hasPrefix("too many parameters") ||
            reason.hasPrefix("invalid length 2, expected fewer elements in array") ||
            reason.prefixMatch(of: #/expected (?:exactly |at most )?(?:1|one) (?:argument|parameter)\b/#) != nil
    }

    private func verifyDefaultEstimationNonce(_ nonce: BigUInt, endpoint: EthereumRPCEndpoint, sender: String) async throws {
        for block in ["latest", "pending"] {
            try await verifySenderNonce(nonce, endpoint: endpoint, sender: sender, block: block)
        }
    }

    private func verifySenderNonce(_ nonce: BigUInt, endpoint: EthereumRPCEndpoint, sender: String, block: String) async throws {
        guard try await senderNonce(endpoint: endpoint, sender: sender, block: block) == nonce else {
            throw TransactionPreparationFailure.gasEstimationFailed
        }
    }

    private func senderNonce(endpoint: EthereumRPCEndpoint, sender: String, block: String) async throws -> BigUInt {
        let encoded = try await transactionCount(endpoint: endpoint, address: sender, block: block)
        guard let nonce = EthereumQuantity.parseUInt256(encoded) else { throw TransactionPreparationFailure.gasEstimationFailed }
        return nonce
    }

    public func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String {
        try await request(
            body: Self.body(method: "eth_sendRawTransaction", params: [signedTxData]), endpoint: endpoint,
            retryPolicy: .never)
    }

    private static func body(method: String, params: [Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": requestID, "method": method, "params": params])
    }

    @concurrent
    private func request<Value: Decodable & Sendable>(
        body: Data,
        endpoint: EthereumRPCEndpoint,
        retryPolicy: RetryPolicy
    ) async throws -> Value {
        try retryPolicy.checkCancellationBeforeDispatch()
        guard endpoint.url.scheme != nil else {
            throw retryPolicy.failureBeforeDispatch(EthereumRPCError.unknown)
        }
        var retryCount = 0
        let requestAuthorization = RPCRequestAuthorization(
            url: endpoint.url,
            allowsAlchemyAuthorization: endpoint.allowsAlchemyAuthorization,
            provider: authorizationProvider
        )

        while true {
            try retryPolicy.checkCancellationBeforeDispatch()
            var authorization: AlchemyAuthorization?
            var failure: Error = EthereumRPCError.unknown
            do {
                authorization = try await requestAuthorization.acquire()
                if endpoint.allowsAlchemyAuthorization {
                    guard authorization != nil else { throw EthereumRPCError.unknown }
                }
            } catch {
                try retryPolicy.checkCancellationBeforeDispatch()
                failure = retryPolicy.failureBeforeDispatch(error)
                guard retryPolicy == .transientFailures, retryCount <= 3 else { throw failure }
                retryCount += 1
                try await waitForRetry()
                continue
            }

            attempt: while true {
                try retryPolicy.checkCancellationBeforeDispatch()
                var request = URLRequest(url: endpoint.url)
                do { try authorizeRequest(&request) } catch { throw retryPolicy.failureBeforeDispatch(error) }
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
                authorization?.apply(to: &request)
                if retryPolicy == .never {
                    let transfer = HTTPResponseTransfer(policy: .nativeRPC, timing: .live)
                    let transport: HTTPTransportResponse
                    do { transport = try await transfer.response(for: request, session: urlSession, receiptGrace: .seconds(30)) }
                    catch { throw transfer.wasDispatched ? error : EthereumRPCError.notSubmitted }
                    guard transfer.wasDispatched else { throw EthereumRPCError.notSubmitted }
                    guard let response = transport.response as? HTTPURLResponse else { throw EthereumRPCError.unknown }
                    if response.statusCode == 401, let rejected = authorization {
                        await requestAuthorization.invalidate(afterUnauthorized: rejected)
                    }
                    guard transport.error == nil, let data = transport.data else { throw EthereumRPCError.unknown }
                    // Once the transfer finishes, validate its receipt even if the caller has timed out.
                    return try await Task<Value, Error> {
                        guard let decoded = try? NativeRPCResponseDecoder.decode(RPCResponse<Value>.self, from: data, expectedID: Self.requestID)
                        else { throw EthereumRPCError.unknown }
                        if let result = decoded.result { return result }
                        guard let error = decoded.error else { throw EthereumRPCError.unknown }
                        throw Self.serverError(code: error.code, message: error.message, responseData: data)
                    }.value
                }
                let transport = try await urlSession.responsePreservingTransportError(for: request)
                try Task.checkCancellation()
                let response = transport.response as? HTTPURLResponse
                let data = transport.data
                let decoded: RPCResponse<Value>?
                do {
                    if let policyError = transport.error as? HTTPResponsePolicyError { throw policyError }
                    decoded = try data.flatMap {
                        try NativeRPCResponseDecoder.decode(RPCResponse<Value>.self, from: $0, expectedID: Self.requestID)
                    }
                } catch is HTTPResponsePolicyError {
                    try Task.checkCancellation()
                    if response?.statusCode == 401, let rejected = authorization {
                        await requestAuthorization.invalidate(afterUnauthorized: rejected)
                    }
                    try Task.checkCancellation()
                    throw EthereumRPCError.unknown
                }
                guard let response else {
                    failure = EthereumRPCError.unknown
                    break attempt
                }
                try Task.checkCancellation()
                if response.statusCode == 401, let rejected = authorization {
                    guard requestAuthorization.reserveUnauthorizedRecovery() else {
                        await requestAuthorization.invalidate(afterUnauthorized: rejected)
                        try Task.checkCancellation()
                        throw EthereumRPCError.unknown
                    }
                    do {
                        let replacement = try await requestAuthorization.replacement(afterUnauthorized: rejected)
                        try Task.checkCancellation()
                        guard let replacement else {
                            failure = EthereumRPCError.unknown
                            break attempt
                        }
                        authorization = replacement
                        continue attempt
                    } catch {
                        try Task.checkCancellation()
                        failure = error
                        break attempt
                    }
                }
                if transport.error != nil {
                    failure = EthereumRPCError.unknown
                    break attempt
                }
                if let result = decoded?.result { return result }
                if let error = decoded?.error {
                    let rpcError = Self.serverError(code: error.code, message: error.message, responseData: data)
                    guard !Self.isTerminalRequestError(code: error.code),
                        retryPolicy.shouldRetry(statusCode: response.statusCode)
                    else { throw rpcError }
                    failure = rpcError
                    break attempt
                }
                if !(200..<300).contains(response.statusCode), !retryPolicy.shouldRetry(statusCode: response.statusCode)
                {
                    throw EthereumRPCError.unknown
                }
                failure = EthereumRPCError.unknown
                break attempt
            }
            guard retryPolicy == .transientFailures, retryCount <= 3 else { throw failure }
            retryCount += 1
            try await waitForRetry()
        }
    }

    public static func estimateGasTransactionObject(for transaction: Transaction) -> [String: Any] {
        var dict: [String: Any] = ["from": transaction.from, "data": transaction.data]
        if !transaction.to.isEmpty { dict["to"] = transaction.to }
        if let nonce = transaction.nonceValue {
            dict["nonce"] = nonce.toHexString(withPrefix: true)
        }
        switch transaction.preparedFee {
        case .legacy(let gasPrice):
            dict["gasPrice"] = gasPrice.toHexString(withPrefix: true)
        case .eip1559(let maxPriorityFeePerGas, let maxFeePerGas):
            dict["type"] = "0x2"
            dict["maxPriorityFeePerGas"] =
                maxPriorityFeePerGas.toHexString(withPrefix: true)
            dict["maxFeePerGas"] = maxFeePerGas.toHexString(withPrefix: true)
            dict["accessList"] = transaction.accessList.map { entry in
                [
                    "address": entry.addressHexString,
                    "storageKeys": entry.storageKeyHexStrings
                ] as [String: Any]
            }
        case .none:
            break
        }
        if let gas = transaction.gas {
            dict["gas"] = transaction.gasLimitValue?.toHexString(withPrefix: true) ?? gas
        }
        if let value = transaction.value, value != String.hexPrefix, value != "0" {
            dict["value"] = EthereumQuantity.parseUInt256(value, allowPrefixless: true)?
                .toHexString(withPrefix: true) ?? value
        }
        return dict
    }
    
    private static func serverError(
        code: Int,
        message: String,
        responseData: Data?
    ) -> EthereumRPCError {
        .serverError(
            code,
            message,
            dataJSON: errorDataJSON(from: responseData)
        )
    }

    private static func errorDataJSON(from responseData: Data?) -> String? {
        guard let responseData,
              let response = try? JSONSerialization.jsonObject(
                  with: responseData,
                  options: [.fragmentsAllowed]
              ) as? [String: Any],
              let error = response["error"] as? [String: Any],
              let value = error["data"] else {
            return nil
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .sortedKeys]
        ) else {
            return nil
        }
        return String(data: encoded, encoding: .utf8)
    }

    private static func isTerminalRequestError(code: Int) -> Bool {
        switch code {
        case -32_700, -32_600, -32_601, -32_602:
            return true
        default:
            return false
        }
    }

}

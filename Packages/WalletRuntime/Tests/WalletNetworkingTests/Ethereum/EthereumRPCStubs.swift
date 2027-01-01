import Foundation
import Synchronization
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletNetworking

enum StubError: Error {
    case expected
}

@MainActor
final class FakeEthereumRPCClient: EthereumFeeRPCClient {

    struct FeeHistoryCall {
        let endpoint: EthereumRPCEndpoint
        let blockCount: UInt
        let newestBlock: String
        let rewardPercentiles: [Double]

        var rpcURL: String { return endpoint.url.absoluteString }
        var allowsAlchemyAuthorization: Bool {
            return endpoint.allowsAlchemyAuthorization
        }
    }

    private let feeHistoryResult: Result<EthereumFeeHistory, Error>
    private let chainIDResult: Result<String, Error>
    private let latestBlockResult: Result<EthereumLatestBlock, Error>?
    private let maxPriorityFeeResult: Result<String, Error>
    private let gasPriceResult: Result<String, Error>

    private(set) var feeHistoryCalls = [FeeHistoryCall]()
    private(set) var chainIDCallCount = 0
    private(set) var latestBlockCallCount = 0
    private(set) var maxPriorityFeeCallCount = 0
    private(set) var gasPriceCallCount = 0

    init(
        feeHistoryResult: Result<EthereumFeeHistory, Error>,
        chainIDResult: Result<String, Error> = .success("0x1"),
        latestBlockResult: Result<EthereumLatestBlock, Error>? = nil,
        maxPriorityFeeResult: Result<String, Error> =
            .failure(StubError.expected),
        gasPriceResult: Result<String, Error> = .failure(StubError.expected)
    ) {
        self.feeHistoryResult = feeHistoryResult
        self.chainIDResult = chainIDResult
        self.latestBlockResult = latestBlockResult
        self.maxPriorityFeeResult = maxPriorityFeeResult
        self.gasPriceResult = gasPriceResult
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        chainIDCallCount += 1
        return try chainIDResult.get()
    }

    @MainActor
    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint, blockCount: UInt, newestBlock: String, rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        feeHistoryCalls.append(
            FeeHistoryCall(
                endpoint: endpoint, blockCount: blockCount, newestBlock: newestBlock,
                rewardPercentiles: rewardPercentiles))
        return try feeHistoryResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        latestBlockCallCount += 1
        if let latestBlockResult { return try latestBlockResult.get() }
        switch feeHistoryResult {
        case .success(let history):
            let latestValue =
                history.baseFeePerGas.count >= 2
                ? history.baseFeePerGas[history.baseFeePerGas.count - 2] : history.baseFeePerGas.last
            let baseFee = latestValue.flatMap { BigUInt(hexString: $0) }.map { $0.toHexString(withPrefix: true) }
            return EthereumLatestBlock(
                number: "0x1", baseFeeField: baseFee.map(EthereumLatestBlock.BaseFeeField.encoded) ?? .missing)
        case .failure:
            return EthereumLatestBlock(number: "0x1", baseFeeField: .missing)
        }
    }

    @MainActor
    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        maxPriorityFeeCallCount += 1
        return try maxPriorityFeeResult.get()
    }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        return try gasPriceResult.get()
    }
}

@MainActor
final class EthereumCoreRPCStub: EthereumReadRPCClient {

    private let chainIDResult: Result<String, Swift.Error>
    var feeHistoryResult: Result<EthereumFeeHistory, Swift.Error>
    var latestBlockResult: Result<EthereumLatestBlock, Swift.Error>
    private let maxPriorityFeeResult: Result<String, Swift.Error>
    private let gasPriceResult: Result<String, Swift.Error>
    var nonceResult: Result<String, Swift.Error>
    private let estimateGasResult: Result<String, Swift.Error>

    var onNonceLookup: (@MainActor () async throws -> Void)?
    var onLatestBlock: (@MainActor () async throws -> Void)?
    var onGasEstimate: ((TransactionDraft) -> Void)?
    private(set) var chainIDCallCount = 0
    private(set) var feeHistoryCallCount = 0
    private(set) var feeHistoryNewestBlocks = [String]()
    private(set) var latestBlockCallCount = 0
    private(set) var maxPriorityFeeCallCount = 0
    private(set) var gasPriceCallCount = 0
    private(set) var balanceCallCount = 0
    private(set) var nonceCallCount = 0
    private(set) var estimateGasCallCount = 0

    init(
        chainIDResult: Result<String, Swift.Error> = .success("0x1"),
        feeHistoryResult: Result<EthereumFeeHistory, Swift.Error> =
            .failure(StubError.expected),
        latestBlockResult: Result<EthereumLatestBlock, Swift.Error> =
            .failure(StubError.expected),
        maxPriorityFeeResult: Result<String, Swift.Error> =
            .failure(StubError.expected),
        gasPriceResult: Result<String, Swift.Error> =
            .failure(StubError.expected),
        nonceResult: Result<String, Swift.Error> = .success("0x0"),
        estimateGasResult: Result<String, Swift.Error> = .success("0x5208")
    ) {
        self.chainIDResult = chainIDResult
        self.feeHistoryResult = feeHistoryResult
        self.latestBlockResult = latestBlockResult
        self.maxPriorityFeeResult = maxPriorityFeeResult
        self.gasPriceResult = gasPriceResult
        self.nonceResult = nonceResult
        self.estimateGasResult = estimateGasResult
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String {
        chainIDCallCount += 1
        return try chainIDResult.get()
    }

    @MainActor
    func fetchFeeHistory(
        endpoint: EthereumRPCEndpoint, blockCount: UInt, newestBlock: String, rewardPercentiles: [Double]
    ) async throws -> EthereumFeeHistory {
        feeHistoryCallCount += 1
        feeHistoryNewestBlocks.append(newestBlock)
        return try feeHistoryResult.get()
    }

    @MainActor
    func fetchMaxPriorityFeePerGas(endpoint: EthereumRPCEndpoint) async throws -> String {
        maxPriorityFeeCallCount += 1
        return try maxPriorityFeeResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        latestBlockCallCount += 1
        try await onLatestBlock?()
        return try latestBlockResult.get()
    }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        return try gasPriceResult.get()
    }

    @MainActor
    func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        balanceCallCount += 1
        return "0x0"
    }

    @MainActor
    func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        nonceCallCount += 1
        try await onNonceLookup?()
        return try nonceResult.get()
    }

    @MainActor
    func estimateGas(network: EthereumNetwork, transaction: TransactionDraft) async throws -> String {
        estimateGasCallCount += 1
        onGasEstimate?(transaction)
        return try estimateGasResult.get()
    }
}

@MainActor
final class EthereumSubmissionRPCStub: EthereumSubmissionRPCClient {
    private let sendResult: Result<String, Error>
    private(set) var submissions = [(endpoint: EthereumRPCEndpoint, signedTxData: String)]()

    init(sendResult: Result<String, Error>) {
        self.sendResult = sendResult
    }

    @MainActor
    func sendRawTransaction(endpoint: EthereumRPCEndpoint, signedTxData: String) async throws -> String {
        submissions.append((endpoint, signedTxData))
        return try sendResult.get()
    }
}

@MainActor
final class EthereumPreparationRPCStub: EthereumReadRPCClient {
    private let nonceResult: Result<String, Error>
    private let gasPriceResult: Result<String, Error>
    private var estimateGasResults: [Result<String, Error>]
    private let nonceRelease: TestDeferred<Void>?
    private let gasPriceRelease: TestDeferred<Void>?
    private let defersEstimateGasCompletions: Bool
    private var pendingEstimateGasCompletions = [TestGate<Void>]()
    private(set) var nonceCallCount = 0
    private(set) var gasPriceCallCount = 0
    private(set) var gasTransactions = [TransactionDraft]()
    var estimateGasCallCount: Int { gasTransactions.count }
    var onEstimateGasCall: (() -> Void)?

    init(
        nonceResult: Result<String, Error> = .success("0x1"),
        gasPriceResult: Result<String, Error> = .success("0x64"),
        estimateGasResults: [Result<String, Error>] = [.success("0x5208"), .success("0x5208")],
        nonceRelease: TestDeferred<Void>? = nil,
        gasPriceRelease: TestDeferred<Void>? = nil,
        defersEstimateGasCompletions: Bool = false
    ) {
        self.nonceResult = nonceResult
        self.gasPriceResult = gasPriceResult
        self.estimateGasResults = estimateGasResults
        self.nonceRelease = nonceRelease
        self.gasPriceRelease = gasPriceRelease
        self.defersEstimateGasCompletions = defersEstimateGasCompletions
    }

    @MainActor
    func fetchChainID(endpoint: EthereumRPCEndpoint) async throws -> String { "0x1" }

    @MainActor
    func fetchGasPrice(endpoint: EthereumRPCEndpoint) async throws -> String {
        gasPriceCallCount += 1
        if let gasPriceRelease { try await gasPriceRelease.value() }
        return try gasPriceResult.get()
    }

    @MainActor
    func fetchLatestBlock(endpoint: EthereumRPCEndpoint) async throws -> EthereumLatestBlock {
        EthereumLatestBlock(number: "0x1", baseFeeField: .missing)
    }

    @MainActor
    func getBalance(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        throw StubError.expected
    }

    @MainActor
    func fetchNonce(endpoint: EthereumRPCEndpoint, for address: String) async throws -> String {
        nonceCallCount += 1
        try await nonceRelease?.value()
        return try nonceResult.get()
    }

    @MainActor
    func estimateGas(network: EthereumNetwork, transaction: TransactionDraft) async throws -> String {
        gasTransactions.append(transaction)
        onEstimateGasCall?()
        guard !estimateGasResults.isEmpty else { throw StubError.expected }
        let result = estimateGasResults.removeFirst()
        if defersEstimateGasCompletions {
            let gate = TestGate<Void>()
            pendingEstimateGasCompletions.append(gate)
            await gate.wait()
        }
        return try result.get()
    }

    @MainActor
    func completeNextEstimateGas() {
        guard !pendingEstimateGasCompletions.isEmpty else { return }
        pendingEstimateGasCompletions.removeFirst().resolve(())
    }
}

final class GasServiceURLProtocol: URLProtocol {

    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    typealias ResponseErrorHandler = @Sendable (HTTPURLResponse) -> Error?

    private struct Registry: Sendable {
        var requestHandlers = [String: RequestHandler]()
        var responseErrorHandlers = [String: ResponseErrorHandler]()
    }
    private static let registry = Mutex(Registry())

    static func setRequestHandler(for url: String, handler: @escaping RequestHandler) {
        registry.withLock { $0.requestHandlers[url] = handler }
    }

    static func removeRequestHandler(for url: String) {
        registry.withLock { registry in
            registry.requestHandlers.removeValue(forKey: url)
            registry.responseErrorHandlers.removeValue(forKey: url)
        }
    }

    static func setResponseErrorHandler(for url: String, handler: @escaping ResponseErrorHandler) {
        registry.withLock { $0.responseErrorHandlers[url] = handler }
    }

    private static func requestHandler(for request: URLRequest) -> RequestHandler? {
        guard let url = request.url?.absoluteString else { return nil }
        return registry.withLock { $0.requestHandlers[url] }
    }

    private static func responseError(for request: URLRequest, response: HTTPURLResponse) -> Error? {
        guard let url = request.url?.absoluteString else { return nil }
        let handler = registry.withLock { $0.responseErrorHandlers[url] }
        return handler?(response)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler(for: request) else {
            client?.urlProtocol(self, didFailWithError: StubError.expected)
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            if let error = Self.responseError(
                for: request,
                response: response
            ) {
                client?.urlProtocol(self, didFailWithError: error)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// ∅ 2026 lil org

import Foundation
import Synchronization
import WalletDomain
import XCTest
@testable import WalletNetworking

@MainActor
class EthereumNetworkingTestCase: XCTestCase {
    let rpcURL = "https://rpc.example/\(UUID().uuidString)"
    let alchemyRPCURL = "https://eth-mainnet.g.alchemy.com/v2"

    var alchemyEndpoint: EthereumRPCEndpoint {
        return .catalog(
            URL(string: alchemyRPCURL)!,
            alchemyNetwork: "eth-mainnet"
        )
    }

    func endpoint(_ value: String) -> EthereumRPCEndpoint {
        return .unauthenticated(URL(string: value)!)
    }

    func makeNetwork(
        chainID: Int,
        rpcURL: String? = nil,
        mightShowPrice: Bool = false
    ) -> EthereumNetwork {
        EthereumNetwork(
            chainId: chainID,
            name: "Test",
            symbol: "ETH",
            nativeCurrencyDecimals: 18,
            rpcEndpoint: endpoint(rpcURL ?? self.rpcURL),
            isTestnet: false,
            mightShowPrice: mightShowPrice,
            explorer: nil
        )
    }

    func editedFields(
        for transaction: TransactionDraft,
        nonce: String? = nil,
        gasPrice: String? = nil,
        priority: String? = nil,
        cap: String? = nil
    ) -> TransactionDraft.EditableFields {
        let fields = transaction.editableFields
        return TransactionDraft.EditableFields(
            nonce: nonce ?? fields.nonce,
            gasPriceGwei: gasPrice ?? fields.gasPriceGwei,
            maxPriorityFeePerGasGwei: priority ?? fields.maxPriorityFeePerGasGwei,
            maxFeePerGasGwei: cap ?? fields.maxFeePerGasGwei
        )
    }

    func fullBaseFees(
        current: String,
        next: String
    ) -> [String] {
        Array(repeating: current, count: 10) + [next]
    }

    func fullRewards(_ row: [String]) -> [[String]] {
        Array(repeating: row, count: 10)
    }

    func curveValues(_ info: GasPriceInfo?) -> [BigUInt]? {
        guard let info else { return nil }
        return [
            info.minimumSliderPriorityFee,
            info.recommendedPriorityFee,
            info.highPriorityFee,
            info.maximumSliderPriorityFee,
        ]
    }

    func makeEIP1559RPCStub(
        chainID: Int = EthereumNetwork.ethMainnetChainId,
        nonceResult: Result<String, Error> = .success("0x0")
    ) -> EthereumCoreRPCStub {
        EthereumCoreRPCStub(
            chainIDResult: .success(String.hex(chainID, withPrefix: true)),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: "0x64",
                        next: "0x6e"
                    ),
                    reward: fullRewards(
                        ["0x2", "0x4"]
                    )
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded("0x64")
                )
            ),
            maxPriorityFeeResult: .success("0x2"),
            gasPriceResult: .success("0x70"),
            nonceResult: nonceResult
        )
    }

    func makeEIP1559RPCStubWithoutFeeSuggestion(
        chainID: Int,
        currentBaseFee: String = "0x64",
        nextBaseFee: String = "0x6e"
    ) -> EthereumCoreRPCStub {
        EthereumCoreRPCStub(
            chainIDResult: .success(
                String.hex(chainID, withPrefix: true)
            ),
            feeHistoryResult: .success(
                EthereumFeeHistory(
                    baseFeePerGas: fullBaseFees(
                        current: currentBaseFee,
                        next: nextBaseFee
                    ),
                    reward: nil
                )
            ),
            latestBlockResult: .success(
                EthereumLatestBlock(
                    number: "0x1",
                    baseFeeField: .encoded(currentBaseFee)
                )
            )
        )
    }

    private func applyPreparationUpdate(_ event: TransactionPreparationEvent, to transaction: inout TransactionDraft) {
        switch event {
        case .nonce(let value): transaction.setSuggestedNonce(value)
        case .gasLimit(let value): transaction.estimatedGasLimit = value
        case .resolvedFee(let update): transaction.applyFeeUpdate(update)
        case .interpretation(let value): transaction.interpretation = value
        case .feeEstimate, .ready: XCTFail("Expected a prepared field update")
        }
    }

    func observePreparation(
        _ transaction: TransactionDraft,
        using ethereum: EthereumTransactionPreparation,
        network: EthereumNetwork,
        forceGasCheck: Bool = false,
        onUpdate: (TransactionDraft) -> Void = { _ in },
        onFeeEstimate: (GasEstimate, TransactionDraft) -> Void = { _, _ in },
        completion: (Result<TransactionDraft, TransactionPreparationFailure>) -> Void
    ) async {
        do {
            var draft = transaction
            for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: forceGasCheck, network: network) {
                try Task.checkCancellation()
                switch event {
                case .nonce, .gasLimit, .resolvedFee, .interpretation:
                    applyPreparationUpdate(event, to: &draft)
                    onUpdate(draft)
                case .feeEstimate(let estimate):
                    estimate.applyBaseFeeContext(to: &draft)
                    onFeeEstimate(estimate, draft)
                case .ready:
                    completion(.success(draft))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            completion(.failure(error as? TransactionPreparationFailure ?? .invalidTransaction))
        }
    }

    func prepare(
        _ transaction: TransactionDraft,
        using ethereum: EthereumTransactionPreparation,
        network: EthereumNetwork,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> TransactionDraft? {
        do {
            var prepared = transaction
            for try await event in ethereum.prepareTransaction(transaction, forceGasCheck: false, network: network) {
                switch event {
                case .ready: return prepared
                case .feeEstimate(let estimate): estimate.applyBaseFeeContext(to: &prepared)
                case .nonce, .gasLimit, .resolvedFee, .interpretation: applyPreparationUpdate(event, to: &prepared)
                }
            }
            XCTFail("Preparation ended without a ready transaction: \(description)", file: file, line: line)
        } catch {
            XCTFail("Unexpected preparation failure: \(error)", file: file, line: line)
        }
        return nil
    }

    func preflight(
        _ transaction: TransactionDraft,
        using ethereum: EthereumTransactionPreparation,
        network: EthereumNetwork,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> TransactionFeePreflightResult {
        do { return try await ethereum.preflightTransactionFee(transaction, network: network) } catch {
            XCTFail("Unexpected preflight failure: \(error)", file: file, line: line)
            return .unavailable(GasEstimate(info: nil, nextBaseFee: nil))
        }
    }

    func fetchEstimate(
        using service: GasService,
        endpoint: EthereumRPCEndpoint? = nil,
        chainID: Int? = nil,
        description: String = "gas estimate",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> GasEstimate {
        do {
            return try await service.fetchEstimate(endpoint: endpoint ?? self.endpoint(rpcURL), chainID: chainID)
        } catch {
            XCTFail("Unexpected estimate failure: \(error) (\(description))", file: file, line: line)
            return GasEstimate(info: nil, nextBaseFee: nil)
        }
    }

    func makeRPCSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GasServiceURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    nonisolated static func httpResponse(
        for request: URLRequest,
        statusCode: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> HTTPURLResponse {
        let url = try XCTUnwrap(request.url, file: file, line: line)
        return try XCTUnwrap(
            HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ),
            file: file,
            line: line
        )
    }

    nonisolated static func bodyData(
        from request: URLRequest,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Data {
        if let body = request.httpBody {
            return body
        }

        let stream = try XCTUnwrap(request.httpBodyStream, file: file, line: line)
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                throw stream.streamError ?? StubError.expected
            }
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return body
    }

    func asyncResult<Value: Sendable>(_ operation: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await operation()) } catch { return .failure(error) }
    }

    func ethereumSendResult(_ operation: () async throws -> String) async -> Result<String, EthereumSendFailure>
    {
        do { return .success(try await operation()) } catch let error as EthereumSendFailure {
            return .failure(error)
        } catch { return .failure(.transport) }
    }

    final class LockedCounter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        @discardableResult
        func increment() -> Int {
            count.withLock {
                $0 += 1; return $0
            }
        }
    }
}

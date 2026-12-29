import XCTest
import WalletDomain
@testable import WalletNetworking

final class EthereumFeePolicyTests: XCTestCase {
    private let network = EthereumNetwork(
        chainId: 1, name: "Ethereum", symbol: "ETH", nativeCurrencyDecimals: 18,
        rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
        isTestnet: false, mightShowPrice: false, explorer: nil
    )

    func testPolicyRejectsMismatchedOrExpiredQuotesButAllowsAnUnreportedChain() {
        var estimate = GasEstimate(info: nil, nextBaseFee: 110, support: .eip1559)
        XCTAssertNotNil(EthereumFeePolicy(network: network, estimate: estimate))
        estimate.lookupWasTimely = false
        XCTAssertNil(EthereumFeePolicy(network: network, estimate: estimate))
        let mismatch = GasEstimate(info: nil, nextBaseFee: 110, support: .eip1559, endpointChainID: 2)
        XCTAssertNil(EthereumFeePolicy(network: network, estimate: mismatch))
    }

    func testPreparationDistinguishesOverflowFromAnUnavailableRecommendation() throws {
        let estimate = GasEstimate(info: .init(recommendedPriorityFee: 1, highPriorityFee: 2),
                                   nextBaseFee: TransactionDraft.maximumUInt256, support: .eip1559)
        let policy = try XCTUnwrap(EthereumFeePolicy(network: network, estimate: estimate))
        let cases: [(TransactionFeeIntent, TransactionPreparationFailure)] = [
            (.automatic, .gasPriceUnavailable),
            (.eip1559(maxPriorityFeePerGas: nil, maxFeePerGas: nil), .invalidTransaction),
            (.legacy(gasPrice: nil), .invalidTransaction),
        ]
        for (intent, expected) in cases {
            let transaction = TransactionDraft(from: "0x1", to: "0x2", value: nil, data: "0x", feeIntent: intent)
            XCTAssertThrowsError(try policy.prepare(transaction)) {
                XCTAssertEqual($0 as? TransactionPreparationFailure, expected)
            }
        }
        let supplied = TransactionDraft(from: "0x1", to: "0x2", value: nil, data: "0x",
            feeIntent: .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: nil), feeSource: .dapp)
        let resolution = try policy.prepare(supplied)
        XCTAssertTrue(resolution.requiresEditing)
        XCTAssertNil(resolution.update)
    }

    func testUserCapIsCheckedBeforeRequestingAnAutomaticPriority() throws {
        let estimate = GasEstimate(info: nil, nextBaseFee: 110, currentBaseFee: 100, support: .eip1559)
        let policy = try XCTUnwrap(EthereumFeePolicy(network: network, estimate: estimate))
        for source in [TransactionFeeSource.dapp, .manual] {
            for intent in [TransactionFeeIntent.automatic, .eip1559(maxPriorityFeePerGas: nil, maxFeePerGas: 109)] {
                let transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil,
                    data: "0x", feeIntent: intent, preparedFee: .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 109),
                    feeProvenance: .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: source))
                let resolution = try policy.prepare(transaction)
                XCTAssertTrue(resolution.requiresEditing)
                XCTAssertNil(resolution.update)
                guard case .userControlledUnsafe = policy.preflight(transaction, observedAt: .now) else {
                    return XCTFail("Missing priority must not hide an insufficient user cap")
                }
            }
        }
    }

    func testUnknownMarketCanExposeCompletedUserFeeForEditingButCannotCertifyItFromOldData() throws {
        let estimate = GasEstimate(info: nil, nextBaseFee: nil, support: .unknown)
        let policy = try XCTUnwrap(EthereumFeePolicy(network: network, estimate: estimate))
        var transaction = TransactionDraft(from: "0x1", to: "0x2", nonce: "0x0", gas: "0x5208", value: nil, data: "0x",
            feeIntent: .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 100), feeSource: .dapp,
            currentBaseFeePerGas: 110)
        let resolution = try policy.prepare(transaction)
        XCTAssertTrue(resolution.requiresEditing)
        let update = try XCTUnwrap(resolution.update)
        XCTAssertEqual(update.preparedFee, .eip1559(maxPriorityFeePerGas: 2, maxFeePerGas: 100))
        XCTAssertEqual(update.provenance, .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .dapp))
        transaction.applyFeeUpdate(update)
        guard case .unavailable = policy.preflight(transaction, observedAt: .now) else {
            return XCTFail("Preflight requires a live observation")
        }
    }
}

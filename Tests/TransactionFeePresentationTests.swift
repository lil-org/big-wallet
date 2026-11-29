import Foundation
import XCTest
import WalletDomain
import WalletNetworking
@testable import WalletFlows
@testable import Big_Wallet

@MainActor
final class TransactionFeePresentationTests: XCTestCase {
    private let rpcURL = "https://rpc.example"
    private func endpoint(_ value: String) -> EthereumRPCEndpoint {
        .unauthenticated(URL(string: value)!)
    }
    private func makeNetwork(chainID: Int, rpcURL: String? = nil, mightShowPrice: Bool = false, decimals: Int = 18) -> EthereumNetwork {
        EthereumNetwork(chainId: chainID, name: "Test", symbol: "ETH", nativeCurrencyDecimals: decimals, rpcEndpoint: endpoint(rpcURL ?? self.rpcURL), isTestnet: false, mightShowPrice: mightShowPrice, explorer: nil)
    }

    func testSixDecimalAmountsAndFeesUseNativeUnitsInBothPresentations() throws {
        let chain = makeNetwork(chainID: 64_240, decimals: 6)
        let transaction = Transaction(from: "0x0", to: "0x1", nonce: "0x0", gas: "0x3e8", value: "0xf4240", data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 500, maxFeePerGas: 2000), currentBaseFeePerGas: 1000)
        XCTAssertEqual(transaction.valueWithSymbol(chain: chain, price: nil, withLabel: false), "1 ETH")
        XCTAssertEqual(transaction.feeSummaryLines(chain: chain, price: nil), ["\(Strings.fee): 2 ETH"])
        let decimalSeparator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(transaction.feeWithSymbol(chain: chain, price: nil), "\(Strings.fee): 1\(decimalSeparator)5 ETH")
        let presentation = PopupPresentation.make(
            networks: NetworkResolver(catalog: nil, catalogOwnedChainIds: [], customSnapshot: { .empty }),
            prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil }
        )
        XCTAssertEqual(presentation.transactionValue(transaction, chain, nil), "\(Strings.value): 1 ETH")
        XCTAssertEqual(presentation.transactionFeeLines(transaction, chain, nil), ["\(Strings.fee): 2 ETH"])
        XCTAssertEqual(EthereumRPC.estimateGasTransactionObject(for: transaction)["value"] as? String, "0xf4240")
        XCTAssertEqual(transaction.maxFeePerGasValue, 2000)
        XCTAssertEqual(transaction.editableFields.maxFeePerGasGwei, "0.000002")
    }

    func testFiatConversionUsesTheNativeCurrencyScale() throws {
        let chain = makeNetwork(chainID: 64_240, mightShowPrice: true, decimals: 6)
        let transaction = Transaction(from: "0x0", to: "0x1", value: "0xf4240", data: "0x")
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let dollars = try XCTUnwrap(formatter.string(from: 2))
        XCTAssertEqual(transaction.valueWithSymbol(chain: chain, price: 2, withLabel: false), "1 ETH ≈ $\(dollars)")
    }
    func testEIP1559FeeSummaryDisplaysOnlyMaximumFee() async throws {
        let chain = makeNetwork(
            chainID: EthereumNetwork.ethMainnetChainId,
            mightShowPrice: true
        )
        let transaction = Transaction(
            from: "0x0",
            to: "0x1",
            gas: String.hex(21_000),
            value: nil,
            data: "0x",
            preparedFee: .eip1559(
                maxPriorityFeePerGas: BigUInt(1_000_000_000),
                maxFeePerGas: BigUInt(10_000_000_000)
            ),
            currentBaseFeePerGas: BigUInt(1_000_000_000)
        )

        XCTAssertNotEqual(
            transaction.estimatedFeeValue,
            transaction.maximumFeeValue
        )
        let maximumFee = try XCTUnwrap(transaction.maximumFeeValue)
        let lines = transaction.feeSummaryLines(chain: chain, price: 200)
        let expectedPrefix =
            "\(Strings.fee): \(maximumFee.eth(shortest: true)) \(chain.symbol)"

        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix(expectedPrefix))
        XCTAssertTrue(lines[0].contains("≈ $"))
    }

    func testEIP1559FeeSummaryDisplaysSingleCalculatingFee() async {
        let chain = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let transaction = Transaction(
            from: "0x0",
            to: "0x1",
            gas: String.hex(21_000),
            value: nil,
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: nil
            )
        )

        XCTAssertEqual(
            transaction.feeSummaryLines(chain: chain, price: nil),
            ["\(Strings.fee): \(Strings.calculating.withEllipsis)"]
        )
    }

    func testLegacyFeeSummaryRemainsUnchanged() async {
        let chain = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let transaction = Transaction(
            from: "0x0",
            to: "0x1",
            gasPrice: "0x3b9aca00",
            gas: String.hex(21_000),
            value: nil,
            data: "0x"
        )

        XCTAssertEqual(
            transaction.feeSummaryLines(chain: chain, price: nil),
            [
                transaction.feeWithSymbol(chain: chain, price: nil),
                transaction.gasPriceWithLabel(chain: chain),
            ]
        )
    }
}

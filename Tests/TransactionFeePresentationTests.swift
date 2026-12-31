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
    private func makeNetwork(chainID: Int, rpcURL: String? = nil, mightShowPrice: Bool = false, decimals: Int = 18, source: RPCSource = .fallback, symbol: String = "ETH") -> ResolvedEthereumNetwork {
        let network = EthereumNetwork(chainId: chainID, name: "Test", symbol: symbol, nativeCurrencyDecimals: decimals, rpcEndpoint: endpoint(rpcURL ?? self.rpcURL), isTestnet: false, mightShowPrice: mightShowPrice, explorer: nil)
        return .init(network: network, source: source)
    }

    func testLocalInterpretationPreservesTransactionBytesAndShowsCompleteUnknownData() async throws {
        let presentation = PopupPresentation.make(prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil })
#if os(macOS)
        let network = makeNetwork(chainID: 1)
#endif
        let inspector = TransactionInspector()
        let known = "0x2e1a7d4d" + String(repeating: "0", count: 62) + "2a"
        for data in [known, "0x12345678" + String(repeating: "ab", count: 8_192), "0xa9059cbb00", "ab"] {
            var transaction = TransactionDraft(from: "0x0", to: "0x1", value: "0x0", data: data)
            transaction.interpretation = try await inspector.interpret(data: transaction.data)
            let expected = data == known ? "withdraw(uint256)\n\n42" : "\(Strings.data): \(data)"
            XCTAssertEqual(transaction.data, data)
            XCTAssertEqual(presentation.transactionDataInterpretation(transaction), expected)
#if os(macOS)
            let description = ApproveTransactionViewController.approvalDescription(transaction: transaction, network: network, price: nil)
            XCTAssertTrue(description.contains(expected))
#endif
        }
    }

    func testApprovalShowsEveryTransferAndFeeDigitAndFractionalGasPrices() throws {
        let presentation = PopupPresentation.make(prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil })
        let separator = Locale.current.decimalSeparator ?? "."
        let network = makeNetwork(chainID: 1)
        XCTAssertEqual(network.network.amountWithSymbol(BigUInt(1_999_999_999_999_999_999)),
                       "1\(separator)999999999999999999 ETH")
        for fee in [PreparedTransactionFee.legacy(gasPrice: 1_500_000_000),
                    .eip1559(maxPriorityFeePerGas: 100_000_000, maxFeePerGas: 1_500_000_000)] {
            let transaction = TransactionDraft(from: "0x0", to: "0x1", gas: "0x5208", value: "0xde0b6b3a7640001", data: "0x",
                preparedFee: fee, currentBaseFeePerGas: 1_000_000_000)
            let value = "1\(separator)000000000000000001 ETH"
            var fees = ["\(Strings.fee): 0\(separator)0000315 ETH"]
            if case .legacy = fee { fees.append("\(Strings.gasPrice): 1\(separator)5 \(Strings.gwei)") }
            XCTAssertEqual(presentation.transactionValue(transaction, network, nil), "\(Strings.value): \(value)")
            XCTAssertEqual(presentation.transactionFeeLines(transaction, network, nil), fees)
#if os(macOS)
            let summary = ApproveTransactionViewController.approvalDescription(transaction: transaction, network: network, price: nil)
            for line in [value] + fees { XCTAssertTrue(summary.components(separatedBy: "\n").contains(line), line) }
#endif
        }
    }

    func testSixDecimalAmountsAndFeesUseNativeUnitsInBothPresentations() throws {
        let chain = makeNetwork(chainID: 64_240, decimals: 6)
        let transaction = TransactionDraft(from: "0x0", to: "0x1", nonce: "0x0", gas: "0x3e8", value: "0xf4240", data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 500, maxFeePerGas: 2000), currentBaseFeePerGas: 1000)
        XCTAssertEqual(transaction.valueWithSymbol(network: chain, price: nil, withLabel: false), "1 ETH")
        XCTAssertEqual(transaction.feeSummaryLines(network: chain, price: nil), ["\(Strings.fee): 2 ETH"])
        let decimalSeparator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(transaction.feeWithSymbol(network: chain, price: nil), "\(Strings.fee): 1\(decimalSeparator)5 ETH")
        let presentation = PopupPresentation.make(
            prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil }
        )
        XCTAssertEqual(presentation.transactionValue(transaction, chain, nil), "\(Strings.value): 1 ETH")
        XCTAssertEqual(presentation.transactionFeeLines(transaction, chain, nil), ["\(Strings.fee): 2 ETH"])
        XCTAssertEqual(EthereumRPC.estimateGasTransactionObject(for: transaction)["value"] as? String, "0xf4240")
        XCTAssertEqual(transaction.maxFeePerGasValue, 2000)
        XCTAssertEqual(transaction.editableFields.maxFeePerGasGwei, "0.000002")
    }

    func testChangedNonceIsVisibleBeforeApprovingAgain() {
        let presentation = PopupPresentation.make(prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil })
        let notice = presentation.transactionNotice(.nonceChanged(42))
        let title = "\(Strings.nonce): 42"
        XCTAssertEqual(notice.title, title)
        XCTAssertEqual(notice.message, Strings.nonceChangedReview)
        let combined = presentation.transactionNotice(.nonceChanged(42, feesUpdated: true))
        XCTAssertEqual(combined.title, title)
        XCTAssertEqual(combined.message, Strings.feesUpdatedReview)
#if os(macOS)
        let transaction = TransactionDraft(from: "0x0", to: "0x1", nonce: "0x2a", value: "0x0", data: "0x")
        let description = ApproveTransactionViewController.approvalDescription(
            transaction: transaction, network: makeNetwork(chainID: 1), price: nil, notice: .nonceChanged(42)
        )
        XCTAssertTrue(description.hasPrefix(title + "\n" + Strings.nonceChangedReview))
#endif
    }

#if os(macOS)
    func testApprovalSummaryShowsTheFullManualNonceUntilReset() {
        let network = makeNetwork(chainID: 1)
        let nonce = "0xfffffffffffffffe"
        var transaction = TransactionDraft(from: "0x0", to: "0x1", nonce: nonce, value: nil, data: "0x")
        let label = "\(Strings.customNonce): 18446744073709551614"
        func summary() -> String {
            ApproveTransactionViewController.approvalDescription(transaction: transaction, network: network, price: nil)
        }
        XCTAssertTrue(summary().contains(label))
        transaction.setSuggestedNonce(nonce)
        XCTAssertFalse(summary().contains(Strings.customNonce))
    }
#endif

    func testInvalidOrOverflowingFiatQuotesLeaveTheNativeAmountVisible() {
        let chain = makeNetwork(chainID: 1, mightShowPrice: true)
        let transaction = TransactionDraft(from: "0x0", to: "0x1", value: "0x1bc16d674ec80000", data: "0x")
        for price in [0, -1, .nan, .infinity, Double.greatestFiniteMagnitude] {
            XCTAssertEqual(transaction.valueWithSymbol(network: chain, price: price, withLabel: false), "2 ETH")
        }
    }

    func testSmallFiatEstimatesKeepCentsAndMarkSubCentAmounts() throws {
        let network = makeNetwork(chainID: 1, mightShowPrice: true)
        let transfer = TransactionDraft(from: "0x0", to: "0x1", value: "0xde0b6b3a7640000", data: "0x")
        let tiny = TransactionDraft(from: "0x0", to: "0x1", value: "0x1", data: "0x")
        let separator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(transfer.valueWithSymbol(network: network, price: 0.23, withLabel: false), "1 ETH ≈ $0\(separator)23")
        XCTAssertEqual(tiny.valueWithSymbol(network: network, price: 2000, withLabel: false),
                       "0\(separator)000000000000000001 ETH < $0\(separator)01")
    }

    func testFiatConversionUsesTheNativeCurrencyScale() throws {
        let chain = makeNetwork(chainID: 64_240, mightShowPrice: true, decimals: 6)
        let transaction = TransactionDraft(from: "0x0", to: "0x1", value: "0xf4240", data: "0x")
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let dollars = try XCTUnwrap(formatter.string(from: 2))
        XCTAssertEqual(transaction.valueWithSymbol(network: chain, price: 2, withLabel: false), "1 ETH ≈ $\(dollars)")
    }

    func testCustomCurrencyScaleCannotHideExactTransferAndFeeAmounts() throws {
        let valueUnits = String(format: Strings.baseUnits, "1000000000000000001")
        let feeUnits = String(format: Strings.baseUnits, "210000000000000")
        let presentation = PopupPresentation.make(
            prices: PriceService(fetchPrices: { nil }), accountName: { _, _ in nil }
        )
        for decimals in [6, 18, 24, 255] {
            let network = makeNetwork(chainID: 64_240, decimals: decimals, source: .custom)
            for fee in [PreparedTransactionFee.legacy(gasPrice: 10_000_000_000),
                        .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 10_000_000_000)] {
                let transaction = TransactionDraft(from: "0x0", to: "0x1", gas: "0x5208", value: "0xde0b6b3a7640001", data: "0x",
                    preparedFee: fee, currentBaseFeePerGas: 1_000_000_000)
                let value = try XCTUnwrap(presentation.transactionValue(transaction, network, nil))
                XCTAssertTrue(value.hasSuffix("(\(valueUnits))"), value)
                let fees = presentation.transactionFeeLines(transaction, network, nil)
                XCTAssertTrue(fees[0].hasSuffix("(\(feeUnits))"), fees[0])
                XCTAssertEqual(EthereumRPC.estimateGasTransactionObject(for: transaction)["value"] as? String, "0xde0b6b3a7640001")
#if os(macOS)
                let description = ApproveTransactionViewController.approvalDescription(transaction: transaction, network: network, price: nil)
                XCTAssertTrue(description.contains(valueUnits))
                XCTAssertTrue(description.contains(feeUnits))
#endif
            }
        }
    }
    func testCustomCurrencySymbolCannotReorderExactAmounts() throws {
        let network = makeNetwork(chainID: 64_240, decimals: 24, source: .custom, symbol: "ETH\u{202e}\u{2069}\n")
        let clean = makeNetwork(chainID: 64_240, decimals: 24, source: .custom)
        let transaction = TransactionDraft(from: "0x0", to: "0x1", gas: "0x5208", value: "0xde0b6b3a7640001", data: "0x",
            preparedFee: .eip1559(maxPriorityFeePerGas: 1_000_000_000, maxFeePerGas: 2_000_000_000))

        XCTAssertEqual(transaction.valueWithSymbol(network: network, price: nil, withLabel: true),
                       transaction.valueWithSymbol(network: clean, price: nil, withLabel: true))
        XCTAssertEqual(transaction.feeSummaryLines(network: network, price: nil),
                       transaction.feeSummaryLines(network: clean, price: nil))
    }

    func testEIP1559FeeSummaryDisplaysOnlyMaximumFee() async throws {
        let chain = makeNetwork(
            chainID: EthereumNetwork.ethMainnetChainId,
            mightShowPrice: true
        )
        let transaction = TransactionDraft(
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
        let lines = transaction.feeSummaryLines(network: chain, price: 200)
        let expectedPrefix =
            "\(Strings.fee): \(maximumFee.eth(shortest: true)) \(chain.network.symbol)"

        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix(expectedPrefix))
        XCTAssertTrue(lines[0].contains("≈ $"))
    }

    func testEIP1559FeeSummaryDisplaysSingleCalculatingFee() async {
        let chain = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let transaction = TransactionDraft(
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
            transaction.feeSummaryLines(network: chain, price: nil),
            ["\(Strings.fee): \(Strings.calculating.withEllipsis)"]
        )
    }

    func testLegacyFeeSummaryRemainsUnchanged() async {
        let chain = makeNetwork(chainID: EthereumNetwork.ethMainnetChainId)
        let transaction = TransactionDraft(
            from: "0x0",
            to: "0x1",
            gasPrice: "0x3b9aca00",
            gas: String.hex(21_000),
            value: nil,
            data: "0x"
        )

        XCTAssertEqual(
            transaction.feeSummaryLines(network: chain, price: nil),
            [
                transaction.feeWithSymbol(network: chain, price: nil),
                "\(Strings.gasPrice): 1 \(Strings.gwei)",
            ]
        )
    }
}

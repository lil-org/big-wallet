import WalletDomain
import Foundation

extension EthereumNetwork {
    func amountWithSymbol(_ amount: BigUInt) -> String {
        amount.exactUnits(decimals: nativeCurrencyDecimals) + " " + ApprovalTextSanitizer.currencySymbol(symbol)
    }
}

extension TransactionDraft {
    var nonEmptyDataWithLabel: String? {
        data.isEmpty || data == "0x" ? nil : dataWithLabel
    }

    var dataWithLabel: String {
        return "\(Strings.data): \(data)"
    }

    private var gasPriceWithLabel: String {
        let price = gasPriceGwei.map { "\($0) \(Strings.gwei)" } ?? Strings.calculating.withEllipsis
        return "\(Strings.gasPrice): \(price)"
    }

    func feeWithSymbol(
        network: ResolvedEthereumNetwork,
        price: Double?,
        label: String = Strings.fee
    ) -> String {
        return formattedNetworkFee(
            estimatedFeeValue,
            network: network,
            price: price,
            label: label
        )
    }

    private func formattedNetworkFee(
        _ fee: BigUInt?,
        network: ResolvedEthereumNetwork,
        price: Double?,
        label: String
    ) -> String {
        let feeString = fee.map { reviewAmount($0, network: network, price: price) } ?? Strings.calculating.withEllipsis
        return "\(label): \(feeString)"
    }

    func feeSummaryLines(
        network: ResolvedEthereumNetwork,
        price: Double?
    ) -> [String] {
        guard usesEIP1559Fees else {
            return [
                feeWithSymbol(network: network, price: price),
                gasPriceWithLabel,
            ]
        }

        return [
            formattedNetworkFee(
                maximumFeeValue,
                network: network,
                price: price,
                label: Strings.fee
            ),
        ]
    }

    func valueWithSymbol(network: ResolvedEthereumNetwork, price: Double?, withLabel: Bool) -> String? {
        guard let value,
              let value = EthereumQuantity.parseUInt256(
                  value,
                  allowPrefixless: true
              ) else {
            return nil
        }
        let valueString = reviewAmount(value, network: network, price: price)
        return withLabel ? "\(Strings.value): " + valueString : valueString
    }

    private func reviewAmount(_ amount: BigUInt, network: ResolvedEthereumNetwork, price: Double?) -> String {
        let chain = network.network
        var result = chain.amountWithSymbol(amount)
        if chain.mightShowPrice {
            result += cost(value: amount, price: price, decimals: chain.nativeCurrencyDecimals)
        }
        if network.source == .custom {
            result += " (" + String(format: Strings.baseUnits, amount.description) + ")"
        }
        return result
    }

    private func cost(value: BigUInt, price: Double?, decimals: Int) -> String {
        guard let price, price.isFinite, price > 0 else { return "" }
        let usd = price * value.unitsDouble(decimals: decimals)
        guard usd.isFinite, usd > 0 || value.isZero else { return "" }
        let formatter = NumberFormatter()
        if usd >= 1 {
            formatter.maximumFractionDigits = 2
            formatter.minimumFractionDigits = 2
        } else {
            formatter.minimumFractionDigits = 2
            formatter.minimumSignificantDigits = 1
            formatter.maximumSignificantDigits = 1
        }
        if let costString = formatter.string(from: NSNumber(value: usd)) {
            let sign = value.isZero ? "=" : "≈"
            return " \(sign) $\(costString)"
        } else {
            return ""
        }
    }

    var displayDataInterpretation: String? {
        let result = externalInterpretation?.appending("\n\n") ?? ""

        if let interpretation = interpretation {
            return result + interpretation
        } else if let nonEmptyDataWithLabel = nonEmptyDataWithLabel {
            return result + nonEmptyDataWithLabel
        } else {
            return externalInterpretation
        }
    }

}

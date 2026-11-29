import WalletDomain
import WalletAuthority
import WalletNetworking
import Foundation

extension Transaction {
    var nonEmptyDataWithLabel: String? {
        if data.count > 2 {
            return dataWithLabel
        } else {
            return nil
        }
    }
    

    var dataWithLabel: String {
        return "\(Strings.data): \(data)"
    }
    

    func gasPriceWithLabel(chain: EthereumNetwork) -> String {
        let gwei: String
        if let gasPriceGwei = gasPriceGwei {
            gwei = String(gasPriceGwei) + (chain.symbolIsETH ? " \(Strings.gwei)" : "")
        } else {
            gwei = Strings.calculating.withEllipsis
        }
        return "\(Strings.gasPrice): \(gwei)"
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
        let chain = network.network
        let feeString: String
        if let fee {
            let costString = chain.mightShowPrice
                ? cost(value: fee, price: price, decimals: chain.nativeCurrencyDecimals)
                : ""
            feeString = fee.formattedUnits(decimals: chain.nativeCurrencyDecimals, shortest: true) +
                " \(currencySymbol(network: network))" +
                costString + baseUnits(fee, network: network)
        } else {
            feeString = Strings.calculating.withEllipsis
        }
        return "\(label): \(feeString)"
    }


    func feeSummaryLines(
        network: ResolvedEthereumNetwork,
        price: Double?
    ) -> [String] {
        guard usesEIP1559Fees else {
            return [
                feeWithSymbol(network: network, price: price),
                gasPriceWithLabel(chain: network.network),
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
        let chain = network.network
        let costString = chain.mightShowPrice ? cost(value: value, price: price, decimals: chain.nativeCurrencyDecimals) : ""
        let valueString = "\(value.formattedUnits(decimals: chain.nativeCurrencyDecimals)) \(currencySymbol(network: network))" + costString + baseUnits(value, network: network)
        return withLabel ? "\(Strings.value): " + valueString : valueString
    }

    private func baseUnits(_ amount: BigUInt, network: ResolvedEthereumNetwork) -> String {
        guard network.source == .custom else { return "" }
        return " (" + String(format: Strings.baseUnits, amount.description) + ")"
    }

    private func currencySymbol(network: ResolvedEthereumNetwork) -> String {
        let symbol = network.network.symbol
        guard network.source == .custom else { return symbol }
        return String(String.UnicodeScalarView(symbol.unicodeScalars.filter {
            switch $0.value {
            case 0...0x1f, 0x7f...0x9f, 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x206f: false
            default: true
            }
        }))
    }
    

    private func cost(value: BigUInt, price: Double?, decimals: Int) -> String {
        guard let price = price else { return "" }
        let nativeValue = value.unitsDouble(decimals: decimals)
        let cost = NSNumber(floatLiteral: price * nativeValue)
        let formatter = NumberFormatter()
        if cost.uintValue > 0 {
            formatter.maximumFractionDigits = 2
            formatter.minimumFractionDigits = 2
        } else {
            formatter.minimumFractionDigits = 2
            formatter.minimumSignificantDigits = 1
            formatter.maximumSignificantDigits = 1
        }
        if let costString = formatter.string(from: cost) {
            let exactly = value.isZero || price.isZero
            let sign = exactly ? "=" : "≈"
            return " \(sign) $\(costString)"
        } else {
            return ""
        }
    }
    

    var diplayDataInterpretation: String? {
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

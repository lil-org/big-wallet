import Foundation

extension SafariRequest {
    public struct Ethereum: Sendable {
        public enum Method: String, Sendable {
            case signTransaction
            case signPersonalMessage
            case signTypedMessage
            case ecRecover
            case requestAccounts
            case addEthereumChain
            case switchEthereumChain
        }

        public let method: Method
        public let address: String
        public let currentChainId: Int?
        public let switchToChainId: Int?
        package let networkProposal: EthereumNetworkFromDapp?
        let transactionInputError: TransactionParsingError?
        let transactionType: ParsedTransactionType?
        private let parametersObject: WireProtocol.JSONObject?
        public var parameters: [String: Any]? { networkProposal?.approvalParameters ?? parametersObject?.json }

        public init?(name: String, json: [String: Any]) {
            guard let method = Method(rawValue: name),
                  let address = json["address"] as? String else { return nil }
            self.address = address
            self.method = method
            currentChainId = (json["chainId"] as? String).flatMap { Int(hexString: $0) }

            let source = json["object"] as? [String: Any]
            let fields = WireProtocol.approvalFields(provider: "ethereum", method: name)
            var selected = source?.filter { fields.contains($0.key) }
            var proposal: EthereumNetworkFromDapp?
            var inputError: TransactionParsingError?
            var declaredType: ParsedTransactionType?
            switch method {
            case .signTransaction:
                if let source, var transaction = selected {
                    if !WireProtocol.unsupportedTransactionFields.isDisjoint(with: source.keys) {
                        inputError = .unsupportedTransactionType
                    } else if !Self.normalizeTransaction(&transaction) {
                        inputError = .invalidParameters
                    } else if let rawType = transaction["type"] as? String {
                        declaredType = Self.parseTransactionType(rawType)
                        if declaredType == nil { inputError = .invalidParameters }
                    }
                    selected = inputError == nil ? transaction : nil
                } else { inputError = .invalidParameters }
            case .addEthereumChain:
                if source?["blockExplorerUrls"] == nil || source?["blockExplorerUrls"] is [String] {
                    proposal = EthereumNetworkFromDapp.from(selected)
                }
                selected = nil
            default: break
            }
            networkProposal = proposal
            transactionType = declaredType
            transactionInputError = inputError
            parametersObject = selected.flatMap { WireProtocol.JSONObject($0) }
            let target = proposal?.chainId ?? (selected?["chainId"] as? String)
            switchToChainId = target.flatMap { Int(hexString: $0) }
        }

        private static func normalizeTransaction(_ fields: inout [String: Any]) -> Bool {
            for (key, value) in fields where key != "accessList" {
                guard value is String || key == "to" && value is NSNull else { return false }
            }
            if fields["input"] != nil || fields["data"] != nil {
                let creation = (fields["to"] as? String ?? "").isEmpty
                var canonical: String?
                for key in ["data", "input"] {
                    guard let value = fields[key] as? String else { continue }
                    let digits = value.cleanHex
                    let even = digits.utf8.count.isMultiple(of: 2)
                    guard !creation || !digits.isEmpty && even,
                          digits.utf8.allSatisfy({ WalletEncoding.hexValue($0) != nil }) else { return false }
                    let normalized = (even ? "0x" : "0x0") + digits.lowercased()
                    guard canonical == nil || canonical == normalized else { return false }
                    canonical = normalized
                }
                fields.removeValue(forKey: "input")
                fields["data"] = canonical
            }
            if let raw = fields["accessList"] {
                guard let entries = raw as? [[String: Any]] else { return false }
                var projected = [[String: Any]]()
                projected.reserveCapacity(entries.count)
                for entry in entries {
                    guard entry["address"] is String, entry["storageKeys"] is [String] else { return false }
                    projected.append(entry.filter { WireProtocol.transactionAccessListFields.contains($0.key) })
                }
                fields["accessList"] = projected
            }
            return true
        }
    }
}

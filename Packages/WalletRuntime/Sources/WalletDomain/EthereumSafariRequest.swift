// ∅ 2026 lil org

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

            fileprivate func approvalParameters(_ values: [String: Any]) -> [String: Any] {
                guard let fields = WireProtocol.approvalFields(provider: "ethereum", method: rawValue) else { return values }
                return values.filter { fields.contains($0.key) }
            }
        }
        
        public let method: Method
        public let address: String
        public let currentChainId: Int?
        public let switchToChainId: Int?
        private let parametersObject: WireProtocol.JSONObject?
        public var parameters: [String: Any]? { parametersObject?.json }
        
        public init?(name: String, json: [String: Any]) {
            guard let method = Method(rawValue: name),
                  let address = json["address"] as? String
            else { return nil }
            self.address = address
            self.method = method
            
            if let currentChainId = json["chainId"] as? String, let chainId = Int(hexString: currentChainId) {
                self.currentChainId = chainId
            } else {
                self.currentChainId = nil
            }
            
            let parameters = (json["object"] as? [String: Any]).map(method.approvalParameters)
            self.parametersObject = parameters.flatMap { WireProtocol.JSONObject($0) }
            
            if let toChainId = parameters?["chainId"] as? String, let chainId = Int(hexString: toChainId) {
                self.switchToChainId = chainId
            } else {
                self.switchToChainId = nil
            }
        }
    }
    
}

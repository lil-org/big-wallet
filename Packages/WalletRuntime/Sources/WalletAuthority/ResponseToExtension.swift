import WalletDomain
// ∅ 2026 lil org

import Foundation

public struct ProviderResponseError: Equatable, Sendable {

    public enum Message: Equatable, Sendable {
        case localized(AuthorityMessages.Key)
        case localizedWithDetail(AuthorityMessages.Key, String)
        case literal(String)

        public func rendered(using messages: AuthorityMessages) -> String {
            switch self {
            case .localized(let key): messages[key]
            case .localizedWithDetail(let key, let detail): messages[key] + "\n\n" + detail
            case .literal(let text): text
            }
        }
    }

    public static let userRejectedCode = 4001
    public static let internalErrorCode = -32_603
    public static let transactionSubmissionUnknownCode = internalErrorCode

    public enum Context: Equatable, Sendable {
        case dataJSON(String)
        case transactionHash(String)
        case transactionRPCError(hash: String, code: Int, message: String, dataJSON: String?)
        case unauthorizedPublicKey(String)
        case transactionSignature(String)
    }

    public let message: Message
    public let code: Int?
    public let context: Context?

    public init(
        message: String,
        code: Int? = nil,
        context: Context? = nil
    ) {
        self.message = .literal(message)
        self.code = code
        self.context = context
    }

    init(messageKey: AuthorityMessages.Key, code: Int? = nil, context: Context? = nil, detail: String? = nil) {
        message = detail.map { .localizedWithDetail(messageKey, $0) } ?? .localized(messageKey)
        self.code = code
        self.context = context
    }

    public func rendered(using messages: AuthorityMessages) -> ProviderResponseError {
        ProviderResponseError(message: message.rendered(using: messages), code: code, context: context)
    }

    // Dapps observe a request expiring and a live rejection as the same event, so every path
    // reporting either uses the same message-code pair. 4001 is the EIP-1193 user-rejected code.
    static var userRejected: ProviderResponseError {
        return ProviderResponseError(messageKey: .canceled, code: userRejectedCode)
    }

    static var internalError: ProviderResponseError {
        return ProviderResponseError(messageKey: .somethingWentWrong, code: internalErrorCode)
    }

    static func ethereumSubmissionUnknown(hash: String?) -> Self {
        .init(messageKey: hash == nil ? .transactionSubmissionUnknownWithoutID : .transactionSubmissionStatusUnknown,
              code: transactionSubmissionUnknownCode, context: hash.map { .transactionHash($0) })
    }

    static var approvalInterrupted: ProviderResponseError {
        ProviderResponseError(messageKey: .approvalInterrupted, code: internalErrorCode)
    }

    static var privateBrowsingUnsupported: ProviderResponseError {
        return ProviderResponseError(
            messageKey: .privateBrowsingUnsupported,
            code: 4200
        )
    }

}

public struct ResponseToExtension: Sendable {

    public enum Result: Sendable {
        case string(String)
        case strings([String])
        case solanaPublicKey(String)
        case null

        var json: Any {
            switch self {
            case .string(let value): return value
            case .strings(let values): return values
            case .solanaPublicKey(let publicKey): return ["publicKey": publicKey]
            case .null: return NSNull()
            }
        }

        init?(json: Any) {
            if json is NSNull { self = .null }
            else if let value = json as? String { self = .string(value) }
            else if let values = json as? [String] { self = .strings(values) }
            else if let value = json as? [String: Any],
                    let publicKey = value["publicKey"] as? String {
                self = .solanaPublicKey(publicKey)
            } else { return nil }
        }
    }

    enum AccountUpdate: Equatable, Sendable {
        case ethereum(address: String, chainId: String)
        case solana(publicKey: String)
        case disconnectEthereum
        case disconnectSolana

        var provider: InpageProvider {
            switch self {
            case .ethereum, .disconnectEthereum: return .ethereum
            case .solana, .disconnectSolana: return .solana
            }
        }

    }

    enum ConfigurationMutation: Equatable, Sendable {
        case accounts([AccountUpdate])
        case ethereumChain(String)
        case revokeSolana(String)
    }

    public enum Payload: Sendable {
        case result(Result)
        case error(ProviderResponseError)
    }

    public let id: Int
    public let name: String
    public let provider: InpageProvider
    public private(set) var payload: Payload
    let mutation: ConfigurationMutation?
    let approvedAccounts: [WalletAccountDescriptor]
    public private(set) var approvalCommitted = false
    private(set) var ethereumSubmissionRuledOut = false
    public let authorizationFailure: Bool
    private var oversizedErrorFallback: ProviderResponseError?

    public init(for request: SafariRequest, error: ProviderResponseError) {
        self.init(for: request, payload: .error(error))
    }

    init(recoveredEthereumTransaction id: Int, payload: Payload, approvalCommitted: Bool = true) {
        self.id = id
        name = SafariRequest.Ethereum.Method.signTransaction.rawValue
        provider = .ethereum
        self.payload = payload
        mutation = nil
        approvedAccounts = []
        self.approvalCommitted = approvalCommitted
        authorizationFailure = false
    }

    init(
        for request: SafariRequest,
        payload: Payload,
        mutation: ConfigurationMutation? = nil,
        approvedAccounts: [WalletAccountDescriptor] = [],
        oversizedErrorFallback: ProviderResponseError? = nil
    ) {
        id = request.id
        name = request.name
        provider = request.provider == .unknown ? .multiple : request.provider
        self.payload = payload
        self.approvedAccounts = approvedAccounts
        self.oversizedErrorFallback = oversizedErrorFallback
        if case .error(let error) = payload,
           case .unauthorizedPublicKey(let publicKey) = error.context,
           provider == .solana, error.code == 4100,
           mutation == .revokeSolana(publicKey) {
            self.mutation = mutation
            authorizationFailure = true
        } else {
            self.mutation = mutation
            authorizationFailure = false
        }
    }

    func rulingOutEthereumSubmission() -> ResponseToExtension {
        var response = self
        response.ethereumSubmissionRuledOut = true
        return response
    }

    func markingApprovalCommitted() -> ResponseToExtension {
        var response = self
        response.approvalCommitted = true
        return response
    }

    var usingOversizedErrorFallback: ResponseToExtension? {
        guard case .error = payload, let oversizedErrorFallback else { return nil }
        var response = self
        response.payload = .error(oversizedErrorFallback)
        response.oversizedErrorFallback = nil
        return response
    }

    public var addsEthereumChain: Bool {
        guard name == SafariRequest.Ethereum.Method.addEthereumChain.rawValue,
              provider == .ethereum,
              case .result = payload else { return false }
        return true
    }

    public func json(messages: AuthorityMessages) -> [String: Any] {
        var json: [String: Any] = [
            "id": id, "name": name, "provider": provider.rawValue,
            "approvalCommitted": approvalCommitted,
        ]
        switch payload {
        case .result(let result):
            json["kind"] = "result"
            json["result"] = result.json
        case .error(let error):
            json["kind"] = "error"
            json["authorizationFailure"] = authorizationFailure
            var value: [String: Any] = [
                "code": error.code ?? ProviderResponseError.internalErrorCode,
                "message": error.message.rendered(using: messages),
            ]
            switch error.context {
            case .dataJSON(let raw):
                value["data"] = raw.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])
                }
            case .transactionHash(let hash): value["data"] = ["transactionHash": hash]
            case .transactionRPCError(let hash, let code, let message, let raw):
                var rpcError: [String: Any] = ["code": code, "message": message]
                rpcError["data"] = raw?.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])
                }
                value["data"] = ["transactionHash": hash, "rpcError": rpcError]
            case .transactionSignature(let signature): value["data"] = ["signature": signature]
            case .unauthorizedPublicKey, nil: break
            }
            json["error"] = value
        }
        return json
    }

    public init?(json: [String: Any]) {
        guard let wire = WireProtocol.object(.nativeResponse, value: json) else { return nil }
        self.init(wire: wire)
    }

    init?(wire: WireProtocol.ValidatedObject) {
        guard wire.contract == .nativeResponse else { return nil }
        let json = wire.json
        guard let id = json["id"] as? Int,
              let name = json["name"] as? String,
              let rawProvider = json["provider"] as? String,
              let provider = InpageProvider(rawValue: rawProvider),
              let committed = json["approvalCommitted"] as? Bool else { return nil }
        let payload: Payload
        let authorizationFailure: Bool
        switch json["kind"] as? String {
        case "result":
            guard let value = json["result"], let result = Result(json: value) else { return nil }
            payload = .result(result)
            authorizationFailure = false
        case "error":
            guard let error = json["error"] as? [String: Any],
                  let code = error["code"] as? Int,
                  let message = error["message"] as? String,
                  let failure = json["authorizationFailure"] as? Bool else { return nil }
            let context: ProviderResponseError.Context?
            if let data = error["data"] {
                guard let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.fragmentsAllowed, .sortedKeys]),
                      let string = String(data: encoded, encoding: .utf8) else { return nil }
                context = .dataJSON(string)
            } else { context = nil }
            payload = .error(.init(message: message, code: code, context: context))
            authorizationFailure = failure
        default: return nil
        }
        self.id = id
        self.name = name
        self.provider = provider
        self.payload = payload
        self.mutation = nil
        self.approvedAccounts = []
        self.approvalCommitted = committed
        self.authorizationFailure = authorizationFailure
    }

}

// ∅ 2026 lil org

import Foundation

public struct InternalSafariRequest: Decodable, Sendable {
    public struct ApprovalPayload: Decodable, Sendable {
        public let selectedAccounts: [Int]?
        public let chainId: String?
        public let cluster: Solana.Cluster?

        public init(from decoder: Decoder) throws {
            let wire = try WireProtocol.object(.approvalPayload, from: decoder)
            try self.init(WireProtocol.NativeCommand.ApprovalPayload(wire: wire))
        }

        fileprivate init(_ payload: WireProtocol.NativeCommand.ApprovalPayload) {
            selectedAccounts = payload.selectedAccounts
            chainId = payload.chainId
            cluster = payload.cluster.map {
                switch $0 {
                case .mainnetBeta: .mainnetBeta
                case .devnet: .devnet
                case .testnet: .testnet
                }
            }
        }
    }

    public struct TransactionSpeedPayload: Decodable, Sendable {
        public enum Interaction: String, Decodable, Sendable { case ended, cancelled }

        public let interaction: Interaction
        public let value: Double

        public init(from decoder: Decoder) throws {
            let wire = try WireProtocol.object(.transactionSpeedPayload, from: decoder)
            try self.init(WireProtocol.NativeCommand.TransactionSpeedPayload(wire: wire))
        }

        fileprivate init(_ payload: WireProtocol.NativeCommand.TransactionSpeedPayload) {
            interaction = switch payload.interaction {
            case .ended: .ended
            case .cancelled: .cancelled
            }
            value = payload.value
        }
    }

    public enum TransactionEditsPayload: Decodable, Sendable {
        case suggested
        case resetNonce
        case custom(Custom)

        public struct Custom: Sendable {
            public let nonce: String?
            public let gasPriceGwei: String?
            public let maxPriorityFeePerGasGwei: String?
            public let maxFeePerGasGwei: String?

            public init(nonce: String?, gasPriceGwei: String?, maxPriorityFeePerGasGwei: String?, maxFeePerGasGwei: String?) {
                self.nonce = nonce
                self.gasPriceGwei = gasPriceGwei
                self.maxPriorityFeePerGasGwei = maxPriorityFeePerGasGwei
                self.maxFeePerGasGwei = maxFeePerGasGwei
            }
        }

        public init(from decoder: Decoder) throws {
            let wire = try WireProtocol.object(.transactionEditsPayload, from: decoder)
            try self.init(WireProtocol.NativeCommand.TransactionEditsPayload(wire: wire))
        }

        fileprivate init(_ payload: WireProtocol.NativeCommand.TransactionEditsPayload) {
            switch payload {
            case .suggested: self = .suggested
            case .resetNonce: self = .resetNonce
            case let .custom(nonce: nonce, gasPriceGwei: gasPrice, maxPriorityFeePerGasGwei: priority, maxFeePerGasGwei: cap):
                self = .custom(Custom(nonce: nonce, gasPriceGwei: gasPrice, maxPriorityFeePerGasGwei: priority, maxFeePerGasGwei: cap))
            }
        }
    }

    public struct ResponseIdentity: Sendable {
        public let configurationKey: String
        public let token: RequestToken

        public init(configurationKey: String, token: RequestToken) {
            self.configurationKey = configurationKey
            self.token = token
        }
    }

    public struct CompletionIdentity: Sendable {
        public let id: Int
        public let configurationKey: String
        public let token: RequestToken

        public init(id: Int, configurationKey: String, token: RequestToken) {
            self.id = id
            self.configurationKey = configurationKey
            self.token = token
        }
    }

    public struct DisconnectIdentity: Sendable {
        public let configurationKey: String
        public let provider: InpageProvider
        public let attempt: String
        public let authority: RequestAuthorityVersion

        public init(configurationKey: String, provider: InpageProvider, attempt: String, authority: RequestAuthorityVersion) {
            self.configurationKey = configurationKey
            self.provider = provider
            self.attempt = attempt
            self.authority = authority
        }
    }

    public struct ResponsePollIdentity: Sendable {
        public let response: ResponseIdentity
        public let maintenance: ResponseMaintenance

        public init(response: ResponseIdentity, maintenance: ResponseMaintenance) {
            self.response = response
            self.maintenance = maintenance
        }
    }

    public struct PopupIdentity: Sendable {
        public let token: RequestToken
        public let reviewToken: UUID?

        public init(token: RequestToken, reviewToken: UUID?) {
            self.token = token
            self.reviewToken = reviewToken
        }
    }

    public enum PageCommand: Sendable {
        case rpc(body: String, chainId: String)
        case getLatestConfiguration(configurationKey: String)
        case disconnect(DisconnectIdentity)
        case acknowledgeResponse(ResponseIdentity)
        case releaseResponse(ResponseIdentity)
        case showApproval(ResponseIdentity)
    }

    public enum WorkerCommand: Sendable {
        case getRecoveryRequests
        case maintainProfile
        case takeConfigurationNotifications(includeRetries: Bool, cycleToken: String)
        case acknowledgeConfigurationNotifications([UUID])
        case applyCompletedResponses([CompletionIdentity])
        case confirmResponse(ResponseIdentity)
        case pollResponse(ResponsePollIdentity)
    }

    public enum PopupCommand: Sendable {
        case getPendingRequests(current: (id: Int, token: RequestToken)?)
        case getApprovalState(PopupIdentity, accountPage: Int = 0, networkPage: Int = 0, messagePage: Int = 0)
        case retryApproval(PopupIdentity)
        case approveRequest(PopupIdentity, ApprovalPayload)
        case rejectRequest(PopupIdentity)
        case setTransactionSpeed(PopupIdentity, TransactionSpeedPayload)
        case applyTransactionEdits(PopupIdentity, TransactionEditsPayload)
        case retryTransaction(PopupIdentity)

        public var identity: PopupIdentity? {
            switch self {
            case .getPendingRequests:
                return nil
            case .getApprovalState(let identity, _, _, _), .retryApproval(let identity),
                 .approveRequest(let identity, _), .rejectRequest(let identity),
                 .setTransactionSpeed(let identity, _), .applyTransactionEdits(let identity, _),
                 .retryTransaction(let identity):
                return identity
            }
        }
    }

    public enum Command: Sendable {
        case page(PageCommand)
        case worker(WorkerCommand)
        case popup(PopupCommand)
        case openApp
    }

    public let id: Int
    package let replyContract: WireProtocol.Message
    public let workflowVersion: Int
    public let command: Command

    public var requestToken: String? {
        guard case .popup(let command) = command else { return nil }
        return command.identity?.token.rawValue
    }

    public init(from decoder: Decoder) throws {
        try self.init(wire: WireProtocol.object(.nativeCommand, from: decoder))
    }

    public init(wire: WireProtocol.ValidatedObject) throws {
        let request = try WireProtocol.NativeCommand(wire: wire)
        id = request.id
        replyContract = request.replyContract
        workflowVersion = request.workflowVersion

        func response(_ key: String, _ token: UUID) -> ResponseIdentity {
            ResponseIdentity(configurationKey: key, token: RequestToken(value: token))
        }
        func popup(_ token: UUID, _ review: UUID? = nil) -> PopupIdentity {
            PopupIdentity(token: RequestToken(value: token), reviewToken: review)
        }

        switch request.body {
        case .openApp:
            command = .openApp
        case let .rpc(body: body, chainId: chainId):
            command = .page(.rpc(body: body, chainId: chainId))
        case let .getLatestConfiguration(configurationKey: key):
            command = .page(.getLatestConfiguration(configurationKey: key))
        case let .disconnect(configurationKey: key, provider: provider, attempt: attempt, authority: authority):
            let source: InpageProvider = switch provider {
            case .ethereum: .ethereum
            case .solana: .solana
            }
            let version = RequestAuthorityVersion(context: authority.context, revisions: ProviderRevisions(authority.revisions),
                                                  ethereumNonceEpoch: authority.ethereumNonceEpoch)
            command = .page(.disconnect(.init(configurationKey: key, provider: source, attempt: attempt, authority: version)))
        case let .acknowledgeResponse(configurationKey: key, requestToken: token):
            command = .page(.acknowledgeResponse(response(key, token)))
        case let .releaseResponse(configurationKey: key, requestToken: token):
            command = .page(.releaseResponse(response(key, token)))
        case let .showApproval(configurationKey: key, requestToken: token):
            command = .page(.showApproval(response(key, token)))
        case let .pollResponse(configurationKey: key, requestToken: token, maintenance: maintenance):
            let mode: ResponseMaintenance = switch maintenance {
            case .none: .none
            case .interactive: .interactive
            case .expire: .expire
            }
            command = .worker(.pollResponse(.init(response: response(key, token), maintenance: mode)))
        case let .confirmResponse(configurationKey: key, requestToken: token):
            command = .worker(.confirmResponse(response(key, token)))
        case .applyCompletedResponses(let items):
            guard Set(items.map(\.requestToken)).count == items.count else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Duplicate completion tokens"))
            }
            command = .worker(.applyCompletedResponses(items.map {
                CompletionIdentity(id: $0.id, configurationKey: $0.configurationKey, token: RequestToken(value: $0.requestToken))
            }))
        case .getRecoveryRequests:
            command = .worker(.getRecoveryRequests)
        case .maintainProfile:
            command = .worker(.maintainProfile)
        case let .takeConfigurationNotifications(cycleToken: cycle, includeRetries: retries):
            command = .worker(.takeConfigurationNotifications(includeRetries: retries, cycleToken: cycle))
        case let .acknowledgeConfigurationNotifications(tokens: tokens):
            guard Set(tokens).count == tokens.count else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Duplicate notification tokens"))
            }
            command = .worker(.acknowledgeConfigurationNotifications(tokens))
        case let .getPendingRequests(payload: current):
            command = .popup(.getPendingRequests(current: current.map { ($0.id, RequestToken(value: $0.requestToken)) }))
        case let .getApprovalState(requestToken: token, payload: pages, reviewToken: review):
            command = .popup(.getApprovalState(popup(token, review), accountPage: pages?.accountPage ?? 0,
                                               networkPage: pages?.networkPage ?? 0, messagePage: pages?.messagePage ?? 0))
        case let .retryApproval(requestToken: token):
            command = .popup(.retryApproval(popup(token)))
        case let .rejectRequest(requestToken: token):
            command = .popup(.rejectRequest(popup(token)))
        case let .approveRequest(requestToken: token, reviewToken: review, payload: payload):
            command = .popup(.approveRequest(popup(token, review), ApprovalPayload(payload)))
        case let .setTransactionSpeed(requestToken: token, reviewToken: review, payload: payload):
            command = .popup(.setTransactionSpeed(popup(token, review), TransactionSpeedPayload(payload)))
        case let .applyTransactionEdits(requestToken: token, reviewToken: review, payload: payload):
            command = .popup(.applyTransactionEdits(popup(token, review), TransactionEditsPayload(payload)))
        case let .retryTransaction(requestToken: token, reviewToken: review):
            command = .popup(.retryTransaction(popup(token, review)))
        }
    }
}

private extension ProviderRevisions {
    init(_ revisions: WireProtocol.NativeCommand.Revisions) {
        ethereum = revisions.ethereum
        solana = revisions.solana
    }
}

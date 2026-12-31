// ∅ 2026 lil org

import Foundation

public enum PopupResponse: Encodable, Sendable {
    case queue(PopupQueueResponse)
    case command(PopupCommandResponse)
    case queueUnavailable

    private enum CodingKeys: String, CodingKey, Sendable { case status }

    public var approvalState: PopupApprovalState? {
        switch self {
        case .command(let command): return command.approvalState
        case .queue, .queueUnavailable: return nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .queue(let queue): try queue.encode(to: encoder)
        case .command(let command): try command.encode(to: encoder)
        case .queueUnavailable:
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("unavailable", forKey: .status)
        }
    }

    package var removingDecorativeImages: Self {
        guard case .command(let command) = self,
              var state = command.approvalState,
              case .review(var review, let actions, let feedback) = state.content else {
            return self
        }
        review.removeDecorativeImages()
        state.content = .review(review, actions: actions, feedback: feedback)
        return .command(command.replacingApprovalState(state))
    }

    package func usingRawTransactionData(label: String) -> Self? {
        guard case .command(let command) = self,
              var state = command.approvalState,
              case .review(var review, let actions, let feedback) = state.content,
              case .sendTransaction(var transaction) = review.content,
              let rawData = transaction.rawTransactionData else { return nil }
        transaction.dataInterpretation = "\(label): \(rawData)"
        review.content = .sendTransaction(transaction)
        state.content = .review(review, actions: actions, feedback: feedback)
        return .command(command.replacingApprovalState(state))
    }
}

public enum PopupCommandStatus: Sendable {
    case ok(editsError: Bool = false)
    case ignored
    case unavailable
}

public struct PopupCommandResponse: Encodable, Sendable {
    public let status: PopupCommandStatus
    public var approvalState: PopupApprovalState?

    private enum CodingKeys: String, CodingKey, Sendable { case status, approval, editsError }

    package func replacingApprovalState(_ state: PopupApprovalState) -> Self {
        var response = self
        response.approvalState = state
        return response
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch status {
        case .ok(let editsError):
            try container.encode("ok", forKey: .status)
            if editsError { try container.encode(true, forKey: .editsError) }
        case .ignored:
            try container.encode("ignored", forKey: .status)
        case .unavailable:
            try container.encode("unavailable", forKey: .status)
        }
        try container.encode(approvalState, forKey: .approval)
    }

    public init(status: PopupCommandStatus, approvalState: PopupApprovalState?) {
        self.status = status
        self.approvalState = approvalState
    }
}

public struct PopupQueueResponse: Encodable, Sendable {
    public enum LayoutDirection: String, Encodable, Sendable { case ltr, rtl }

    public let currentRequest: PopupQueueItem?
    public let pendingCount: Int
    public let currentReviewPending: Bool
    public let completedResponses: [PopupQueueItem]
    public let strings: [String: String]
    public let layoutDirection: LayoutDirection

    public init(currentRequest: PopupQueueItem?, pendingCount: Int, currentReviewPending: Bool,
                completedResponses: [PopupQueueItem], strings: [String: String], layoutDirection: LayoutDirection) {
        self.currentRequest = currentRequest
        self.pendingCount = pendingCount
        self.currentReviewPending = currentReviewPending
        self.completedResponses = completedResponses
        self.strings = strings
        self.layoutDirection = layoutDirection
    }
}

public struct PopupQueueItem: Encodable, Sendable {
    public let id: Int
    public let requestToken: String
    public let configurationKey: String

    public init(id: Int, requestToken: String, configurationKey: String) {
        self.id = id
        self.requestToken = requestToken
        self.configurationKey = configurationKey
    }
}

public struct PopupApprovalState: Encodable, Sendable {
    public enum Action: String, Encodable, Sendable {
        case approve, reject, editTransaction, setTransactionSpeed, retryTransaction
    }

    public enum RecoveryAction: String, Encodable, Sendable { case retry, reject }

    public enum Content: Sendable {
        case review(PopupReview, actions: [Action], feedback: String?)
        case authenticating, working, missing
        case error(message: String, actions: [RecoveryAction])
    }

    public let id: Int
    public var content: Content

    private enum CodingKeys: String, CodingKey, Sendable {
        case id, state, actions, error, review
    }

    public var canReject: Bool {
        switch content {
        case .review(_, let actions, _): return actions.contains(.reject)
        case .error(_, let actions): return actions.contains(.reject)
        case .authenticating, .working, .missing: return false
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        switch content {
        case .review(let review, let actions, let feedback):
            try container.encode("review", forKey: .state)
            try container.encode(actions, forKey: .actions)
            try container.encode(review, forKey: .review)
            try container.encodeIfPresent(feedback, forKey: .error)
        case .error(let message, let actions):
            try container.encode("error", forKey: .state)
            try container.encode(actions, forKey: .actions)
            try container.encode(message, forKey: .error)
        case .authenticating:
            try container.encode("authenticating", forKey: .state)
            try container.encode([Action](), forKey: .actions)
        case .working:
            try container.encode("working", forKey: .state)
            try container.encode([Action](), forKey: .actions)
        case .missing:
            try container.encode("missing", forKey: .state)
            try container.encode([Action](), forKey: .actions)
        }
    }

    public init(id: Int, content: Content) {
        self.id = id
        self.content = content
    }
}

public struct PopupReview: Encodable, Sendable {
    public enum Content: Sendable {
        case accountSelection(PopupSelectionReview)
        case signMessage(PopupMessageReview)
        case sendTransaction(PopupTransactionReview)
        case addChain(PopupChainReview)
    }

    public let reviewToken: UUID
    public let title: String
    public var content: Content

    private enum CodingKeys: String, CodingKey, Sendable { case reviewToken, title, kind }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reviewToken.uuidString.lowercased(), forKey: .reviewToken)
        try container.encode(title, forKey: .title)
        switch content {
        case .accountSelection(let review):
            try container.encode("accountSelection", forKey: .kind)
            try review.encode(to: encoder)
        case .signMessage(let review):
            try container.encode("signMessage", forKey: .kind)
            try review.encode(to: encoder)
        case .sendTransaction(let review):
            try container.encode("sendTransaction", forKey: .kind)
            try review.encode(to: encoder)
        case .addChain(let review):
            try container.encode("addChain", forKey: .kind)
            try review.encode(to: encoder)
        }
    }

    public mutating func removeDecorativeImages() {
        switch content {
        case .accountSelection(var review):
            review.removeDecorativeImages()
            content = .accountSelection(review)
        case .signMessage(var review):
            review.account.icon = nil
            content = .signMessage(review)
        case .sendTransaction(var review):
            review.account.icon = nil
            content = .sendTransaction(review)
        case .addChain:
            break
        }
    }

    public init(reviewToken: UUID, title: String, content: Content) {
        self.reviewToken = reviewToken
        self.title = title
        self.content = content
    }
}

public struct PopupDisplayAccount: Encodable, Sendable {
    public let name: String
    public let address: String
    public var icon: String?

    public init(name: String, address: String, icon: String?) {
        self.name = name
        self.address = address
        self.icon = icon
    }
}

public struct PopupAccountChoice: Encodable, Sendable {
    public let accountIndex: Int
    public let address: String
    public let coin: InpageProvider

    public init(accountIndex: Int, address: String, coin: InpageProvider) {
        self.accountIndex = accountIndex
        self.address = address
        self.coin = coin
    }
}

public struct PopupSelectableAccount: Encodable, Sendable {
    public var display: PopupDisplayAccount
    public let accountIndex: Int
    public let coin: InpageProvider

    private enum CodingKeys: String, CodingKey { case accountIndex, coin }

    public func encode(to encoder: Encoder) throws {
        try display.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accountIndex, forKey: .accountIndex)
        try container.encode(coin, forKey: .coin)
    }

    public init(display: PopupDisplayAccount, accountIndex: Int, coin: InpageProvider) {
        self.display = display
        self.accountIndex = accountIndex
        self.coin = coin
    }
}

public struct PopupNetworkOption: Encodable, Sendable {
    public let chainId: String
    public let name: String
    public let isCustom: Bool
    public let isSelected: Bool

    public init(chainId: String, name: String, isCustom: Bool, isSelected: Bool) {
        self.chainId = chainId
        self.name = name
        self.isCustom = isCustom
        self.isSelected = isSelected
    }
}

public struct PopupSelectionReview: Encodable, Sendable {
    public var accounts: [PopupSelectableAccount]
    public let accountPage: Int
    public let accountPageCount: Int
    public let selectedAccounts: [PopupAccountChoice]
    public let networks: [PopupNetworkOption]?
    public let networkPage: Int
    public let networkPageCount: Int
    public let networkCatalogRevision: String
    public let canSelectNetwork: Bool
    public let allowsEmptySelection: Bool
    public let emptyMessage: String?
    public let primaryTitle: String?

    public mutating func removeDecorativeImages() {
        for index in accounts.indices { accounts[index].display.icon = nil }
    }

    public init(accounts: [PopupSelectableAccount], accountPage: Int = 0, accountPageCount: Int = 1,
                selectedAccounts: [PopupAccountChoice] = [], networks: [PopupNetworkOption]?,
                networkPage: Int = 0, networkPageCount: Int = 1,
                networkCatalogRevision: UUID,
                canSelectNetwork: Bool, allowsEmptySelection: Bool, emptyMessage: String?, primaryTitle: String?) {
        self.accounts = accounts
        self.accountPage = accountPage
        self.accountPageCount = accountPageCount
        self.selectedAccounts = selectedAccounts
        self.networks = networks
        self.networkPage = networkPage
        self.networkPageCount = networkPageCount
        self.networkCatalogRevision = networkCatalogRevision.uuidString.lowercased()
        self.canSelectNetwork = canSelectNetwork
        self.allowsEmptySelection = allowsEmptySelection
        self.emptyMessage = emptyMessage
        self.primaryTitle = primaryTitle
    }
}

public struct PopupClusterOption: Encodable, Sendable {
    public let value: Solana.Cluster
    public let label: String
    public let isSelected: Bool

    public init(value: Solana.Cluster, label: String, isSelected: Bool) {
        self.value = value
        self.label = label
        self.isSelected = isSelected
    }
}

public struct PopupClusterSelection: Sendable {
    public let clusters: [PopupClusterOption]
    public let requiresSelection: Bool

    public init(clusters: [PopupClusterOption], requiresSelection: Bool) {
        self.clusters = clusters
        self.requiresSelection = requiresSelection
    }
}

public struct PopupMessageReview: Encodable, Sendable {
    public let meta: String
    public let messagePage: Int
    public let messagePageCount: Int
    public var account: PopupDisplayAccount
    public let clusterSelection: PopupClusterSelection?

    private enum CodingKeys: String, CodingKey, Sendable {
        case meta, messagePage, messagePageCount, account, clusters, requiresClusterSelection
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(meta, forKey: .meta)
        try container.encode(messagePage, forKey: .messagePage)
        try container.encode(messagePageCount, forKey: .messagePageCount)
        try container.encode(account, forKey: .account)
        if let clusterSelection {
            try container.encode(clusterSelection.clusters, forKey: .clusters)
            try container.encode(clusterSelection.requiresSelection, forKey: .requiresClusterSelection)
        }
    }

    public init(meta: String, messagePage: Int = 0, messagePageCount: Int = 1,
                account: PopupDisplayAccount, clusterSelection: PopupClusterSelection?) {
        self.meta = meta
        self.messagePage = messagePage
        self.messagePageCount = messagePageCount
        self.account = account
        self.clusterSelection = clusterSelection
    }
}

public struct PopupTransactionReview: Encodable, Sendable {
    public var account: PopupDisplayAccount
    public let networkName: String
    public let destination: String
    public let manualNonce: String?
    public let balance: String?
    public let valueLine: String?
    public let feeLines: [String]
    public internal(set) var dataInterpretation: String?
    package var rawTransactionData: String?
    public let canBackOffRefresh: Bool
    public let slider: PopupTransactionSlider
    public let editor: PopupTransactionEditor
    public let notice: PopupTransactionNotice?

    private enum CodingKeys: String, CodingKey, Sendable {
        case account, networkName, destination, manualNonce, balance, valueLine, feeLines, dataInterpretation
        case canBackOffRefresh, slider, editor, notice
    }

    public init(account: PopupDisplayAccount, networkName: String, destination: String, manualNonce: String? = nil, balance: String?, valueLine: String?, feeLines: [String], dataInterpretation: String?, canBackOffRefresh: Bool, slider: PopupTransactionSlider, editor: PopupTransactionEditor, notice: PopupTransactionNotice?) {
        self.account = account
        self.networkName = networkName
        self.destination = destination
        self.manualNonce = manualNonce
        self.balance = balance
        self.valueLine = valueLine
        self.feeLines = feeLines
        self.dataInterpretation = dataInterpretation
        self.canBackOffRefresh = canBackOffRefresh
        self.slider = slider
        self.editor = editor
        self.notice = notice
    }
}

public struct PopupTransactionSlider: Encodable, Sendable {
    public let visible: Bool
    public let position: Double
    public let maximum: Double

    public init(visible: Bool, position: Double, maximum: Double) {
        self.visible = visible
        self.position = position
        self.maximum = maximum
    }
}

public struct PopupTransactionEditor: Encodable, Sendable {
    public enum Fee: Sendable {
        case legacy(gasPriceGwei: String)
        case eip1559(maxPriorityFeePerGasGwei: String, maxFeePerGasGwei: String)
    }

    public let nonce: String
    public let fee: Fee
    public let suggestedFee: Fee?
    public let canResetNonce: Bool

    private enum CodingKeys: String, CodingKey, Sendable {
        case nonce, canResetNonce, usesEIP1559, gasPriceGwei, maxPriorityFeePerGasGwei, maxFeePerGasGwei
        case suggestedGasPriceGwei, suggestedMaxPriorityFeePerGasGwei, suggestedMaxFeePerGasGwei
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(nonce, forKey: .nonce)
        if canResetNonce { try container.encode(true, forKey: .canResetNonce) }
        switch fee {
        case .legacy(let gasPrice):
            try container.encode(false, forKey: .usesEIP1559)
            try container.encode(gasPrice, forKey: .gasPriceGwei)
        case .eip1559(let priority, let maximum):
            try container.encode(true, forKey: .usesEIP1559)
            try container.encode(priority, forKey: .maxPriorityFeePerGasGwei)
            try container.encode(maximum, forKey: .maxFeePerGasGwei)
        }
        switch suggestedFee {
        case .legacy(let gasPrice):
            try container.encode(gasPrice, forKey: .suggestedGasPriceGwei)
        case .eip1559(let priority, let maximum):
            try container.encode(priority, forKey: .suggestedMaxPriorityFeePerGasGwei)
            try container.encode(maximum, forKey: .suggestedMaxFeePerGasGwei)
        case nil:
            break
        }
    }

    public init(nonce: String, fee: Fee, suggestedFee: Fee?, canResetNonce: Bool = false) {
        self.nonce = nonce
        self.fee = fee
        self.suggestedFee = suggestedFee
        self.canResetNonce = canResetNonce
    }
}

public struct PopupTransactionNotice: Encodable, Sendable {
    public let title: String
    public let message: String?

    public init(title: String, message: String?) {
        self.title = title
        self.message = message
    }
}

public struct PopupChainReview: Encodable, Sendable {
    public let chainName: String
    public let rpcURL: String
    public let chainId: String
    public let currencySymbol: String
    public let currencyDecimals: Int

    public init(chainName: String, rpcURL: String, chainId: String, currencySymbol: String, currencyDecimals: Int) {
        self.chainName = chainName
        self.rpcURL = rpcURL
        self.chainId = chainId
        self.currencySymbol = currencySymbol
        self.currencyDecimals = currencyDecimals
    }
}

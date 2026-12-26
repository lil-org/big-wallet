import Foundation
import WalletDomain

public struct PopupNetworkCatalog: Equatable, Sendable {
    public let networks: [EthereumNetwork]
    public let customNetworkIDs: Set<Int>

    init(networks: [EthereumNetwork], customNetworkIDs: Set<Int>) {
        self.networks = networks
        self.customNetworkIDs = customNetworkIDs
    }
}

@MainActor
public enum PopupAuthorityResponse {
    case queue(pending: [ExtensionBridge.QueueEntry], completed: [ExtensionBridge.QueueEntry])
    case queueUnavailable
    case command(status: PopupCommandStatus, state: PopupAuthorityState?)
}

@MainActor
public struct PopupAuthorityState {
    public enum Content {
        case review(PopupReviewSnapshot)
        case authenticating, working, missing
        case error(message: AuthorityMessages.Key, actions: [PopupApprovalState.RecoveryAction])
    }

    public let id: Int
    public let host: String?
    public let content: Content
    public let transactionMutationAllowed: Bool

    init(id: Int, host: String? = nil, content: Content, transactionMutationAllowed: Bool = false) {
        self.id = id
        self.host = host
        self.content = content
        self.transactionMutationAllowed = transactionMutationAllowed
    }
}

@MainActor
public struct PopupReviewSnapshot {
    public struct Selection {
        public let selectedAccounts: Set<SpecificWalletAccount>
        public let network: EthereumNetwork?
    }

    public struct PreparedTransaction {
        public let snapshot: TransactionApprovalSnapshot
        public let balance: String?
    }

    public enum Content {
        case selectAccount(action: SelectAccountAction, draft: Selection)
        case switchAccount(action: SelectAccountAction, draft: Selection)
        case approveMessage(SignMessageAction)
        case approveTransaction(action: SendTransactionAction, transaction: PreparedTransaction)
        case addEthereumChain(AddEthereumChainAction)
    }

    public let reviewToken: UUID
    public let content: Content
    public let reviewCatalog: WalletReviewCatalog?
    public let feedback: AuthorityMessages.Key?
    public let networkCatalog: PopupNetworkCatalog?

    init(reviewToken: UUID, content: Content, reviewCatalog: WalletReviewCatalog?,
                feedback: AuthorityMessages.Key?, networkCatalog: PopupNetworkCatalog? = nil) {
        self.reviewToken = reviewToken
        self.content = content
        self.reviewCatalog = reviewCatalog
        self.feedback = feedback
        self.networkCatalog = networkCatalog
    }

    package var canSelectEthereumNetwork: Bool {
        switch content {
        case .selectAccount(let action, let draft), .switchAccount(let action, let draft):
            return action.coinType.map { $0 == .ethereum } ?? (
                action.initiallyConnectedProviders.contains(.ethereum) ||
                    draft.selectedAccounts.contains { $0.account.coin == .ethereum } ||
                    reviewCatalog?.orderedAccounts.contains { $0.account.coin == .ethereum } == true
            )
        case .approveMessage, .approveTransaction, .addEthereumChain:
            return false
        }
    }
}

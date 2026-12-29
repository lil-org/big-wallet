import Foundation
import WalletDomain

public struct ReviewedTransaction: Equatable, Sendable {
    let approvedAccount: WalletAccountDescriptor
    let resolvedNetwork: ResolvedEthereumNetwork
    let networkIdentity: DappApprovalDecision.NetworkIdentity
    let nonce: BigUInt
    let gasLimit: BigUInt
    let fee: PreparedTransactionFee
    let draft: TransactionDraft

    var nonceIsAutomatic: Bool { draft.nonceIsAutomatic }
    var feeProvenance: TransactionFeeProvenance { draft.feeProvenance }

    init?(_ draft: TransactionDraft, reviewedNetwork network: ResolvedEthereumNetwork, approvedAccount: WalletAccountDescriptor) {
        guard let nonce = draft.nonceValue, let gasLimit = draft.gasLimitValue,
              let fee = draft.preparedFee, let identity = DappApprovalDecision.NetworkIdentity(network) else { return nil }
        self.approvedAccount = approvedAccount
        resolvedNetwork = network
        networkIdentity = identity
        self.nonce = nonce
        self.gasLimit = gasLimit
        self.fee = fee
        self.draft = draft
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.approvedAccount == rhs.approvedAccount && lhs.networkIdentity == rhs.networkIdentity &&
            lhs.nonce == rhs.nonce && lhs.nonceIsAutomatic == rhs.nonceIsAutomatic &&
            lhs.gasLimit == rhs.gasLimit && lhs.fee == rhs.fee && lhs.feeProvenance == rhs.feeProvenance &&
            lhs.preservesPayload(of: rhs.draft)
    }

    private func preservesPayload(of original: TransactionDraft) -> Bool {
        draft.from == original.from && draft.to == original.to && draft.value == original.value &&
            draft.data == original.data && draft.accessList == original.accessList && draft.feeIntent == original.feeIntent
    }

    func isApplicable(to action: SendTransactionAction) -> Bool {
        guard approvedAccount.matches(walletID: action.walletId, account: action.account),
              networkIdentity == DappApprovalDecision.NetworkIdentity(action.resolvedNetwork),
              preservesPayload(of: action.transaction), action.transaction.permitsGasLimit(gasLimit),
              fee.isStructurallyValid,
              draft.feeBasisBaseFeePerGas.map(TransactionDraft.isValidUInt256) != false else { return false }
        switch fee {
        case .legacy:
            return feeProvenance.maxPriorityFeePerGas == nil && feeProvenance.maxFeePerGas == nil
        case .eip1559:
            return feeProvenance.gasPrice == nil
        }
    }
}

public struct PreflightedTransaction: Sendable {
    public let review: ReviewedTransaction
    let deadline: ContinuousClock.Instant
    let transaction: TransactionDraft

    init(review: ReviewedTransaction, currentBaseFeePerGas: BigUInt?, nextBaseFeePerGas: BigUInt?, deadline: ContinuousClock.Instant) {
        var transaction = review.draft
        transaction.currentBaseFeePerGas = currentBaseFeePerGas
        transaction.nextBaseFeePerGas = nextBaseFeePerGas
        self.init(review: review, deadline: deadline, transaction: transaction)
    }

    private init(review: ReviewedTransaction, deadline: ContinuousClock.Instant, transaction: TransactionDraft) {
        self.review = review
        self.deadline = deadline
        self.transaction = transaction
    }

    func isCurrent(at now: ContinuousClock.Instant) -> Bool { now < deadline }

    func resolved(for action: SendTransactionAction) -> Self? {
        guard review.isApplicable(to: action),
              transaction.feeBasisBaseFeePerGas.map(TransactionDraft.isValidUInt256) != false else { return nil }
        var result = action.transaction
        let nonce = review.nonce.toHexString(withPrefix: true)
        if review.nonceIsAutomatic { result.setSuggestedNonce(nonce) }
        else { result.nonce = nonce }
        result.gas = review.gasLimit.toHexString(withPrefix: true)
        result.replacePreparedFee(review.fee, provenance: review.feeProvenance)
        result.currentBaseFeePerGas = transaction.feeBasisBaseFeePerGas
        result.nextBaseFeePerGas = nil
        return Self(review: review, deadline: deadline, transaction: result)
    }
}

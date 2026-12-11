import CryptoKit
import Foundation
import WalletDomain

enum TransactionReviewBinding {
    static func preservesPayload(_ candidate: Transaction, reviewed: Transaction) -> Bool {
        candidate.from == reviewed.from &&
            candidate.to == reviewed.to && candidate.value == reviewed.value &&
            candidate.data == reviewed.data && candidate.accessList == reviewed.accessList &&
            candidate.feeIntent == reviewed.feeIntent
    }
}

struct ReplacementNonce: Codable, Equatable, Sendable {
    struct PopupDraft: Codable, Equatable, Sendable {
        let claimID: UUID
        let catalogDigest: Data
    }

    let nonce: String
    let networkDigest: Data
    var popupDraft: PopupDraft?

    init?(consent: ReviewConsent) {
        guard case .transaction(let execution) = consent.decision,
              consent.request.authorizedAccount == execution.approvedAccount else { return nil }
        self.init(execution: execution)
    }

    init?(execution: DappApprovalDecision.TransactionExecution) {
        guard !execution.nonceIsAutomatic else { return nil }
        nonce = execution.nonce.toHexString(withPrefix: true)
        networkDigest = Self.digest(execution.reviewedNetwork)
    }

    var isValid: Bool {
        networkDigest.count == SHA256.Digest.byteCount &&
            (popupDraft == nil || popupDraft?.catalogDigest.count == SHA256.Digest.byteCount) &&
            Transaction.parseNonce(nonce)?.toHexString(withPrefix: true) == nonce
    }

    func restoring(to action: DappRequestAction, authorizedAccount: WalletAccountDescriptor?, catalog: WalletReviewCatalog?) -> DappRequestAction? {
        guard case .approveTransaction(let transfer) = action,
              authorizedAccount?.matches(walletID: transfer.walletId, account: transfer.account) == true,
              let network = DappApprovalDecision.NetworkIdentity(transfer.resolvedNetwork) else { return nil }
        if let popupDraft, catalog.flatMap(Self.catalogDigest) != popupDraft.catalogDigest { return action }
        guard Self.digest(network) == networkDigest else { return popupDraft == nil ? nil : action }
        var transaction = transfer.transaction
        transaction.nonce = nonce
        return .approveTransaction(.init(transaction: transaction, resolvedNetwork: transfer.resolvedNetwork,
            walletId: transfer.walletId, account: transfer.account))
    }

    static func catalogDigest(_ catalog: WalletReviewCatalog) -> Data? {
        let available = WalletAccountCatalog(accounts: catalog.orderedAccounts.map { WalletAccountDescriptor(walletID: $0.walletId, account: $0.account) })
        guard let ordered = try? available.canonicalData() else { return nil }
        var hash = SHA256()
        hash.update(data: Data((catalog.identity.generation?.uuidString ?? "").utf8))
        hash.update(data: Data(SHA256.hash(data: catalog.identity.catalogData)))
        hash.update(data: ordered)
        return Data(hash.finalize())
    }

    private static func digest(_ network: DappApprovalDecision.NetworkIdentity) -> Data {
        let fields = [String(network.chainID), String(network.nativeCurrencyDecimals), network.source.rawValue,
                      String(network.allowsAlchemyAuthorization), network.canonicalRPCURL]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)))
    }
}

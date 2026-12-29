import WalletAuthority
import WalletDomain

@MainActor
func forbidden(review: NativeApprovalReview, draft: TransactionDraft, grant: WalletAuthenticationGrant) {
    _ = review.approveTransaction(draft, authorization: grant)
}

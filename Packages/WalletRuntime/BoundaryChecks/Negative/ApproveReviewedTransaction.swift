import WalletAuthority

@MainActor
func forbidden(review: NativeApprovalReview, transaction: ReviewedTransaction, grant: WalletAuthenticationGrant) {
    _ = review.approveTransaction(transaction, authorization: grant)
}

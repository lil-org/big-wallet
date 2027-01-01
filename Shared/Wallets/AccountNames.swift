import WalletDomain

@MainActor
struct AccountNames {
    let wallet: (WalletSnapshot) -> String?
    let account: (String, WalletAccount) -> String?

    func name(for wallet: WalletSnapshot, account: WalletAccount? = nil) -> String? {
        if let account { return self.account(wallet.id, account) }
        return self.wallet(wallet)
    }

    func label(for account: WalletAccount, walletID: String) -> String {
        self.account(walletID, account) ?? account.croppedAddress
    }
}

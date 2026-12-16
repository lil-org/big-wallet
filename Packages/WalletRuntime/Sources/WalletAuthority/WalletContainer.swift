import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

final class WalletContainer: Hashable, Equatable {

    let id: String
    let key: WalletStoredKey
    private(set) lazy var encryptedMaterialDigest = key.encryptedMaterialDigest

    var isMnemonic: Bool {
        return key.isMnemonic
    }

    var accounts: [WalletAccount] {
        return (0..<key.accountCount).compactMap({ key.account(index: $0) })
    }

    init(id: String, key: WalletStoredKey) {
        self.id = id
        self.key = key
    }

    convenience init?(validating id: String, data: Data) {
        guard !id.isEmpty, id.utf8.count <= 256,
              let key = WalletStoredKey.importJSON(json: data, requireCompleteAccounts: true) else { return nil }
        self.init(id: id, key: key)
        let catalog = WalletAccountCatalog(wallets: [self])
        guard catalog.accounts.count == key.accountCount, catalog.hasValidAccounts else { return nil }
    }

    func getAccount(password: SecretBytes, coin: WalletCoin) throws -> WalletAccount {
        let wallet = key.wallet(password: password)
        defer { wallet?.invalidate() }
        guard let account = key.accountForCoin(coin: coin, wallet: wallet) else { throw WalletKeyStoreError.invalidPassword }
        return account
    }

    func privateKey(password: SecretBytes, account: WalletAccount) throws -> WalletPrivateKey {
        if isMnemonic {
            let wallet = key.wallet(password: password)
            defer { wallet?.invalidate() }
            guard let privateKey = wallet?.privateKey(coin: account.coin, derivationPath: account.derivationPath) else { throw WalletKeyStoreError.invalidPassword }
            return privateKey
        } else {
            guard let privateKey = key.privateKey(coin: account.coin, password: password) else { throw WalletKeyStoreError.invalidPassword }
            return privateKey
        }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: WalletContainer, rhs: WalletContainer) -> Bool {
        return lhs.id == rhs.id
    }

}


extension WalletSnapshot {
    init(_ wallet: WalletContainer) {
        self.init(id: wallet.id, isMnemonic: wallet.isMnemonic, accounts: wallet.accounts,
                  encryptedMaterialDigest: wallet.encryptedMaterialDigest)
    }
}

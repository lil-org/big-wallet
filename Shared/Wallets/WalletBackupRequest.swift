import WalletAuthority
import WalletDomain

struct WalletBackupRequest {
    let wallet: WalletSnapshot
    let account: WalletAccount?

    init(wallet: WalletSnapshot, account: WalletAccount? = nil) {
        self.wallet = wallet
        self.account = account
    }

    var kind: WalletSecretExport {
        wallet.isMnemonic && account == nil ? .mnemonic : .privateKey
    }

    var reason: AuthenticationReason { kind == .mnemonic ? .showSecretWords : .showPrivateKey }
    var passwordReason: String { kind == .mnemonic ? Strings.toShowSecretWords : Strings.toShowPrivateKey }
    var warning: String { kind == .mnemonic ? Strings.secretWordsGiveFullAccess : Strings.privateKeyGivesFullAccess }
    var title: String { kind == .mnemonic ? Strings.secretWords : Strings.privateKey }

    @MainActor
    func makeChallenge(using wallets: WalletsManager) async throws -> WalletAuthenticationChallenge {
        try await wallets.makeExportChallenge(wallet: wallet, account: account, kind: kind)
    }

    @MainActor
    func export(using wallets: WalletsManager, authorization: WalletAuthenticationGrant) async throws -> WalletExportedSecret {
        switch kind {
        case .mnemonic: try await wallets.exportMnemonic(wallet: wallet, authorization: authorization)
        case .privateKey: try await wallets.exportPrivateKey(wallet: wallet, account: account, authorization: authorization)
        }
    }
}

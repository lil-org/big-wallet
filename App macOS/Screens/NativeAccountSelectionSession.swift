import WalletDomain
import WalletAuthority
import WalletNetworking
import Cocoa

enum NativeAccountSelectionMode {
    case selectAccount, switchAccount
}

@MainActor
final class NativeAccountSelectionSession {
    let review: NativeApprovalReview
    let coinType: WalletCoin?
    var selectedAccounts: Set<SpecificWalletAccount>
    let initiallyConnectedProviders: Set<InpageProvider>
    let mode: NativeAccountSelectionMode
    var network: EthereumNetwork?

    private let completion: (
        [SpecificWalletAccount]?,
        EthereumNetwork?
    ) -> Void
    private(set) var hasCompleted = false

    init(
        action: SelectAccountAction,
        mode: NativeAccountSelectionMode,
        review: NativeApprovalReview,
        completion: @escaping (
            [SpecificWalletAccount]?,
            EthereumNetwork?
        ) -> Void
    ) {
        self.review = review
        coinType = action.coinType
        selectedAccounts = action.selectedAccounts
        initiallyConnectedProviders = action.initiallyConnectedProviders
        self.mode = mode
        network = action.network
        self.completion = completion
    }

    var canSelectEthereumNetwork: Bool {
        if let coinType {
            return coinType == .ethereum
        }
        return initiallyConnectedProviders.contains(.ethereum) ||
            selectedAccounts.contains { $0.account.coin == .ethereum }
    }

    var needsNetworkSelection: Bool {
        needsNetworkSelection(for: selectedAccounts)
    }

    private func needsNetworkSelection(for accounts: some Sequence<SpecificWalletAccount>) -> Bool {
        network == nil && accounts.contains { $0.account.coin == .ethereum }
    }

    func canSubmitSelection() -> Bool {
        !selectedAccounts.isEmpty && !needsNetworkSelection
    }

    func complete(
        accounts: [SpecificWalletAccount]?,
        beforeCompletion: () -> Void = {}
    ) {
        guard review.isActive, !hasCompleted else { return }
        if let accounts, needsNetworkSelection(for: accounts) { return }
        hasCompleted = true
        beforeCompletion()
        guard review.isActive else { return }
        completion(accounts, network)
    }
}

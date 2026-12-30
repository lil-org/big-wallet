import SwiftUI
import WalletDomain
import WalletAuthority

@MainActor @Observable
final class AccountListPresentation {
    let tableView: RightClickTableView
    let scroll: NSScrollView
    var status: WalletListStatus?

    init() {
        let table = RightClickTableView()
        tableView = table
        scroll = table.makeScrollView(rowHeight: 40, size: NSSize(width: 250, height: 280))
    }

    func updateLoadState(_ manager: WalletsManager, isLoading: Bool, isCreating: Bool = false, offersRecovery: Bool = false) {
        guard !manager.isStoreReady || isCreating else { status = nil; return }
        let failed: Bool
        if case .failed = manager.loadState { failed = true } else { failed = false }
        let retry = failed && !isLoading && !isCreating
        status = WalletListStatus(message: offersRecovery ? Strings.walletRecoveryAvailable : (retry ? Strings.failedToLoad : Strings.loading),
                                  showsRetry: failed, canRetry: retry, showsProgress: !retry)
    }
}

struct AccountsListView<Header: View, Footer: View>: View {
    let list: AccountListPresentation
    let retry: () -> Void
    @ViewBuilder let header: Header
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            header
            if let status = list.status {
                WalletStatusBanner(status: status, retry: retry)
                    .layoutPriority(1)
            }
            WalletControl(list.scroll)
                .frame(maxWidth: .infinity, minHeight: 36, maxHeight: .infinity)
            footer
        }
    }
}

struct WalletManagementHeader: View {
    let preferences: NSButton?
    let add: NSButton

    var body: some View {
        HStack(spacing: 4) {
            if let preferences {
                WalletControl(preferences).frame(width: 35, height: 34)
            } else {
                Color.clear.frame(width: 35)
            }
            WalletScreenTitle(Strings.wallets)
            WalletControl(add).frame(width: 35, height: 34)
        }
        .frame(height: 34)
        .padding(.horizontal, 12)
        .padding(.top, 24)
        .padding(.bottom, 12)
    }
}

@MainActor @Observable
final class AccountSelectionPresentation {
    struct Selection: Equatable {
        let accounts: Set<SpecificWalletAccount>
        let network: EthereumNetwork?
    }

    let title: String
    let origin = NSTextField(labelWithString: "")
    var connected = false
    var needsNetwork = false
    var showsNetwork = false
    var networkName = Strings.selectNetwork
    var mainnet = true
    var selection: Selection?
    var canSubmit: Bool { selection != nil }
    var canCancel = true
    var canSelectNetwork = false

    init(mode: NativeAccountSelectionMode) {
        title = mode == .selectAccount ? Strings.selectAccount : Strings.switchAccount
        origin.textColor = .secondaryLabelColor
        origin.alignment = .center
        origin.setApprovalOrigin(nil)
    }

    var primaryTitle = Strings.connect
    var secondaryTitle = Strings.cancel
}

struct AccountSelectionHeader: View {
    let presentation: AccountSelectionPresentation

    var body: some View {
        VStack(spacing: 14) {
            WalletControl(presentation.origin)
                .frame(height: 16)
            WalletScreenTitle(presentation.title)
                .frame(maxWidth: 200, minHeight: 68, maxHeight: 68)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }
}

struct AccountSelectionActions: View {
    let presentation: AccountSelectionPresentation
    let cancel: () -> Void
    let disconnect: () -> Void
    let selectNetwork: () -> Void
    let submit: () -> Void

    var primaryAction: () -> Void {
        let action = presentation.needsNetwork ? selectNetwork : submit
        let selection = presentation.selection
        return { [presentation] in
            guard let selection, presentation.selection == selection else { return }
            action()
        }
    }

    var secondaryAction: () -> Void { presentation.connected ? disconnect : cancel }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { actions }.fixedSize()
            VStack(spacing: 6) { actions }
        }
        .controlSize(.large)
        .padding(.horizontal, 10)
        .padding(.top, 14)
        .padding(.bottom, 20)
    }

    @ViewBuilder private var actions: some View {
        Button(presentation.secondaryTitle, action: secondaryAction)
            .id(presentation.connected)
            .keyboardShortcut(presentation.connected ? nil : .cancelAction)
            .disabled(!presentation.canCancel)
            .accessibilityIdentifier("safari.approval.reject")
        if presentation.showsNetwork {
            AccountNetworkButton(presentation: presentation, select: selectNetwork)
        }
        WalletSubmitButton(
            title: presentation.primaryTitle,
            identifier: presentation.needsNetwork ? "safari.approval.selectNetwork" : "safari.approval.approve",
            isEnabled: presentation.canSubmit, action: primaryAction
        )
        .id(presentation.needsNetwork)
    }
}

struct AccountNetworkButton: View {
    let presentation: AccountSelectionPresentation
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            Image(systemName: "network")
                .font(.system(size: 14, weight: presentation.mainnet ? .regular : .semibold))
                .foregroundStyle(presentation.mainnet ? Color.primary : .accentColor)
        }
        .frame(width: 32)
        .help(presentation.networkName)
        .accessibilityLabel(Strings.network)
        .accessibilityValue(presentation.networkName)
        .accessibilityHint(Strings.selectNetwork)
        .accessibilityIdentifier("wallet.network")
        .disabled(!presentation.canSelectNetwork)
    }
}

enum WalletAccountListRow: Equatable {
    case mnemonicWalletHeader(WalletSnapshot)
    case privateKeyWalletsHeader
    case account(wallet: WalletSnapshot, account: WalletAccount)

    var wallet: WalletSnapshot? {
        switch self {
        case .mnemonicWalletHeader(let wallet), .account(let wallet, _): wallet
        case .privateKeyWalletsHeader: nil
        }
    }

    var account: WalletAccount? {
        guard case .account(_, let account) = self else { return nil }
        return account
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.mnemonicWalletHeader(let left), .mnemonicWalletHeader(let right)):
            left.hasSameAccountSource(as: right)
        case (.privateKeyWalletsHeader, .privateKeyWalletsHeader):
            true
        case (.account(let left, let first), .account(let right, let second)):
            left.hasSameAccountSource(as: right) && first == second
        default:
            false
        }
    }

    static func makeRows(wallets: [WalletSnapshot]) -> [Self] {
        var rows = [Self]()
        for section in WalletAccountSection.sections(for: wallets) {
            rows.append(section.mnemonicWallet.map(Self.mnemonicWalletHeader) ?? .privateKeyWalletsHeader)
            rows.append(contentsOf: section.entries.lazy.map { .account(wallet: $0.wallet, account: $0.account) })
        }
        return rows
    }
}

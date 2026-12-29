import SwiftUI
import WalletDomain
import WalletAuthority

struct WalletAccountSection {
    struct Entry {
        let wallet: WalletSnapshot
        let account: WalletAccount

        func represents(_ other: Self) -> Bool {
            wallet.hasSameAccountSource(as: other.wallet) && account == other.account
        }
    }

    let mnemonicWallet: WalletSnapshot?
    let entries: [Entry]

    static func sections(for wallets: [WalletSnapshot]) -> [Self] {
        var sections = [Self]()
        var keys = [Entry]()
        for wallet in wallets {
            if wallet.isMnemonic {
                sections.append(Self(mnemonicWallet: wallet, entries: wallet.accounts.map { Entry(wallet: wallet, account: $0) }))
            } else if let account = wallet.accounts.first {
                keys.append(Entry(wallet: wallet, account: account))
            }
        }
        if !keys.isEmpty { sections.append(Self(mnemonicWallet: nil, entries: keys)) }
        return sections
    }
}

struct AccountIconView: View {
    let image: PlatformSpecificImage?
    var diameter: CGFloat = 30

    var body: some View {
        Group {
            if let image {
#if os(macOS)
                Image(nsImage: image).resizable()
#else
                Image(uiImage: image).resizable()
#endif
            } else {
                Color.clear
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct WalletAccountLabel: View {
    var title: String
    let image: PlatformSpecificImage?
    var isSelected = false
    var isDisabled = false
    var identifier: String?
    var fullAddress: String?

    var body: some View {
        HStack(spacing: spacing) {
            AccountIconView(image: image)
            Text(verbatim: title)
                .lineLimit(1)
                .truncationMode(.middle)
#if os(macOS)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(isSelected ? Color(nsColor: .selectedMenuItemTextColor) : .primary)
#else
                .font(.title3.weight(.medium))
#endif
                .accessibilityLabel(fullAddress ?? title)
                .accessibilityIdentifier(identifier ?? "wallet.account.name")
        }
        .opacity(isDisabled ? 0.4 : 1)
    }

    private var spacing: CGFloat {
#if os(macOS)
        4
#else
        12
#endif
    }
}

struct WalletListStatus: Equatable {
    let message: String
    var showsRetry = false
    var canRetry = false
    var showsProgress = false
    var retryTitle = Strings.tryAgain
}

struct WalletStatusBanner: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let status: WalletListStatus
    let retry: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 8) {
                    message
                    actions.fixedSize()
                }
            }
            VStack(spacing: 8) {
                message
                HStack { actions }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
#if os(macOS)
        .background(Color(nsColor: .controlBackgroundColor))
#else
        .background(Color(uiColor: .secondarySystemGroupedBackground))
#endif
    }

    private var message: some View {
        Text(verbatim: status.message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("wallet-load-message")
    }

    @ViewBuilder private var actions: some View {
        if status.showsProgress { ProgressView().controlSize(.small) }
        if status.showsRetry {
            Button(action: retry) {
                Text(status.retryTitle)
#if !os(macOS)
                    .frame(minHeight: 44)
#endif
            }
                .disabled(!status.canRetry)
                .accessibilityIdentifier("wallet-load-retry")
        }
    }
}

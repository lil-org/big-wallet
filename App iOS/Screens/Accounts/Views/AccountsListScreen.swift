import SwiftUI

@MainActor @Observable
final class AccountsListPresentation {
    enum State { case loading, failedToLoad, noData, hasData }

    var state = State.loading
    var status: WalletListStatus?
    var canRetryLoad = false
    var showsNameFailure = false
}

struct AccountsListScreen: View {
    let presentation: AccountsListPresentation
    let table: WalletActivityTableView
    let addWallet: () -> Void
    let retry: () -> Void

    var body: some View {
        ZStack {
            WalletControl(table)
                .opacity(presentation.state == .hasData ? 1 : 0)
                .accessibilityHidden(presentation.state != .hasData)
                .allowsHitTesting(presentation.state == .hasData)
            switch presentation.state {
            case .loading:
                ProgressView(Strings.loading)
            case .failedToLoad:
                WalletStatusScreen(title: Strings.failedToLoad, symbol: "xmark.octagon", actionTitle: Strings.tryAgain,
                                   isEnabled: presentation.canRetryLoad, action: retry)
            case .noData:
                WalletStatusScreen(title: Strings.nothingHere, symbol: "wind", actionTitle: Strings.addWallet, action: addWallet)
            case .hasData:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(presentation.state == .hasData ? Color(uiColor: .systemBackground) : Color(uiColor: .systemGroupedBackground))
    }
}

struct WalletTableTitle: View {
    let title: String
    let status: WalletListStatus?
    let showsNameFailure: Bool
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            WalletScreenTitle(title)
            if let status { WalletStatusBanner(status: status, retry: retry) }
            if showsNameFailure {
                Text(Strings.failedToSaveName)
                    .foregroundStyle(.red)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 16)
                    .accessibilityIdentifier("wallet-rename-failure")
            }
        }
    }
}

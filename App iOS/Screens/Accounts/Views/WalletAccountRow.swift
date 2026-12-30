import SwiftUI

struct WalletAccountRow: View {
    let title: String
    let coinName: String
    let image: UIImage?
    let showActions: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            WalletAccountLabel(title: title, image: image)
            Spacer(minLength: 0)
            Button(action: showActions) {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.tint)
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .walletMenuButton()
            .accessibilityLabel("\(title), \(coinName)")
            .accessibilityIdentifier("wallet.account.actions")
        }
        .frame(minHeight: 50)
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }
}

extension View {
    func walletMenuButton() -> some View {
        buttonStyle(.plain)
#if os(visionOS)
            .tint(.primary)
            .hoverEffect(.highlight)
#endif
    }
}

import SwiftUI

struct AccountOptionRow: View {
    let title: String
    let isEnabled: Bool
    var compact = false
    var activate: (() -> Void)?

    var body: some View {
        Text(verbatim: title)
            .font(compact ? .body.bold() : .system(size: 21, weight: .bold))
            .foregroundStyle(isEnabled ? Color.primary : Color(nsColor: .disabledControlTextColor))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.quaternary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if isEnabled { activate?() }
            }
            .disabled(!isEnabled)
    }
}

struct AccountManagementGuidance: View {
    var body: some View {
        Text(Strings.manageWalletsToConnect)
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }
}

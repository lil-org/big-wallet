import SwiftUI
import WalletDomain

struct AccountEditorScreen: View {
    let preview: AccountPreviewState
#if os(macOS)
    let scroll: NSScrollView
    let cancel: () -> Void
#else
    let table: WalletActivityTableView
#endif
    let retry: () -> Void
    let save: () -> Void

    var body: some View {
        VStack(spacing: 0) {
#if os(macOS)
            WalletScreenTitle(Strings.editAccounts)
                .frame(height: 68)
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 18)
            list
                .padding(.horizontal, 20)
            WalletDialogActions(canCancel: !preview.isSaving, cancel: cancel, submit: submit)
                .padding(.top, 30)
                .padding(.bottom, 32)
#else
            list
            submit
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.regularMaterial)
#endif
        }
    }

    private var submit: WalletSubmitButton {
        WalletSubmitButton(identifier: "account-preview-save", isEnabled: preview.canSave,
                           isWorking: preview.isSaving, action: save)
    }

    private var rows: some View {
#if os(macOS)
        WalletControl(scroll)
#else
        WalletControl(table)
#endif
    }

    private var list: some View {
        VStack(spacing: 0) {
            rows
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if preview.accounts.isEmpty { status }
                }
            if !preview.accounts.isEmpty { status }
        }
    }

    @ViewBuilder private var status: some View {
        if preview.loadPresentation != .hidden {
            VStack(spacing: 8) {
                if preview.loadPresentation == .failed {
                    Text(Strings.failedToLoad)
                        .multilineTextAlignment(.center)
                    Button(Strings.tryAgain, action: retry)
                        .disabled(!preview.canRetry)
                        .accessibilityIdentifier("account-preview-retry")
                } else {
                    ProgressView(Strings.loading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92)
            .background(.background)
        }
    }
}

struct AccountPreviewRow: View {
    let preview: AccountPreviewState
    let account: WalletAccount
    let title: String
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: String(account.previewDerivationIndex))
                .foregroundStyle(.tertiary)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(minWidth: 16)
#if os(macOS)
            AccountIconView(image: account.image, diameter: 20)
#else
            AccountIconView(image: account.image)
#endif
            Text(verbatim: title)
#if !os(macOS)
                .font(.title3.weight(.medium))
#endif
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(isOn: Binding(get: { preview.isEnabled(account) }, set: { selected in
                if selected != preview.isEnabled(account) { toggle() }
            })) {
                Text(verbatim: "\(title), \(account.coin.name), \(account.address)")
            }
            .labelsHidden()
            .disabled(!preview.canEdit)
            .accessibilityIdentifier("account-preview-toggle.\(account.derivationPath)")
        }
#if os(macOS)
        .padding(.leading, 4)
        .padding(.trailing, 12)
#else
        .padding(.horizontal, 12)
        .frame(minHeight: 50)
#endif
    }
}

import SwiftUI

struct WalletImportScreen: View {
    let state: WalletImportState
#if os(macOS)
    let field: NSTextField
    let cancel: () -> Void
#else
    let field: SecretImportTextView
    let paste: () -> Void
    @ScaledMetric(relativeTo: .title3) var textSize: CGFloat = 21
#endif
    let submit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
#if os(macOS)
            WalletScreenTitle(Strings.importWallet)
                .frame(height: 68)
                .padding(.horizontal, 16)
                .padding(.top, 24)
            WalletControl(field)
                .frame(width: 190)
                .frame(minHeight: 60, idealHeight: 150, maxHeight: 150)
                .padding(.top, 18)
            validationMessage
            Spacer(minLength: 4)
            WalletDialogActions(canCancel: state.phase.allowsCancellation, cancel: cancel, submit: submitButton)
                .padding(.bottom, 32)
#else
            WalletScreenTitle(Strings.importWallet)
            Text(Strings.importWalletTextFieldPlaceholder)
                .font(.system(size: textSize))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .padding(.bottom, 20)
                .padding(.horizontal, 13)
                .opacity(state.hasInput ? 0 : 1)
                .accessibilityHidden(true)
                .overlay { WalletControl(field) }
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 16)
                .padding(.top, 18)
            validationMessage
            actions
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
#endif
        }
    }

#if !os(macOS)
    var actions: WalletImportActions {
        WalletImportActions(canPaste: state.phase.acceptsInput, paste: paste, submit: submitButton)
    }
#endif

    private var submitButton: WalletSubmitButton {
        WalletSubmitButton(title: state.submitTitle, identifier: "wallet.import.submit", isEnabled: state.canSubmit,
                           isWorking: state.phase.isWaiting, action: submit)
    }

    @ViewBuilder private var validationMessage: some View {
        if let message = state.inputError {
            Text(verbatim: message)
#if os(macOS)
                .font(.caption)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.85)
#else
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
#endif
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("wallet.import.error")
        }
    }
}

#if !os(macOS)
struct WalletImportActions: View {
    let canPaste: Bool
    let paste: () -> Void
    let submit: WalletSubmitButton

    var body: some View {
        HStack(spacing: 12) {
            Button(action: paste) {
                Text(Strings.paste)
                    .foregroundStyle(Color(uiColor: .label))
#if os(visionOS)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color(uiColor: .systemGray2), in: RoundedRectangle(cornerRadius: 12))
#else
                    .frame(maxWidth: .infinity, minHeight: 36)
#endif
            }
#if os(visionOS)
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
#else
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 12))
#endif
            .disabled(!canPaste)
            .accessibilityIdentifier("wallet.import.paste")
            submit
        }
    }
}
#endif

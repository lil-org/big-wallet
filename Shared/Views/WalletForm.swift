import SwiftUI

struct WalletSubmitButton: View {
    var title = Strings.ok
    var identifier = "wallet.submit"
    var isEnabled = true
    var isWorking = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .opacity(isWorking ? 0 : 1)
                .overlay { if isWorking { ProgressView().controlSize(.small) } }
#if !os(macOS)
                .frame(maxWidth: .infinity, minHeight: 36)
#endif
        }
        .disabled(!isEnabled || isWorking)
#if os(macOS)
        .keyboardShortcut(.defaultAction)
        .controlSize(.large)
#else
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 12))
#endif
        .accessibilityLabel(isWorking ? Strings.loading : title)
        .accessibilityIdentifier(identifier)
    }
}

#if os(macOS)
struct WalletDialogActions: View {
    var canCancel = true
    var cancelIdentifier = "wallet.cancel"
    let cancel: () -> Void
    let submit: WalletSubmitButton

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { actions }.fixedSize()
            VStack(spacing: 6) { actions }
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder private var actions: some View {
        Button(Strings.cancel, action: cancel)
            .keyboardShortcut(.cancelAction)
            .controlSize(.large)
            .disabled(!canCancel)
            .accessibilityIdentifier(cancelIdentifier)
        submit
    }
}
#endif

enum PasswordStep {
    case create, repeatAfterCreate, enter

    var title: String {
        switch self {
        case .create: Strings.createPassword
        case .repeatAfterCreate: Strings.repeatPassword
        case .enter: Strings.enterPassword
        }
    }
}

@MainActor @Observable
final class PasswordPresentation {
    var step: PasswordStep?
    var canSubmit = false
    var isSaving = false
    var isUnavailable: Bool { step == nil }
    var title: String { step?.title ?? Strings.failedToLoad }

#if os(macOS)
    var reason = ""
    var canCancel = true
    var submitTitle: String { isUnavailable ? Strings.tryAgain : Strings.ok }
#else
    var showsLogo = false
    var isCreating: Bool { step == .create || step == .repeatAfterCreate }
#endif
}

struct WalletPasswordScreen: View {
    let presentation: PasswordPresentation
#if os(macOS)
    let field: NSSecureTextField
    let cancel: () -> Void
#else
    @ScaledMetric(relativeTo: .title2) var inputHeight: CGFloat = 52
    let field: UITextField
    let retry: () -> Void
#endif
    let submit: () -> Void

    var body: some View {
#if os(macOS)
        VStack(spacing: 0) {
            WalletScreenTitle(presentation.title)
                .padding(.horizontal, 16)
                .frame(height: 68)
                .padding(.top, 24)
            Text(verbatim: presentation.reason)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .frame(height: 32)
            WalletControl(field)
                .frame(width: 160, height: 22)
                .padding(.top, 28)
            Spacer(minLength: 12)
            WalletDialogActions(
                canCancel: presentation.canCancel,
                cancelIdentifier: "safari.authentication.cancel", cancel: cancel,
                submit: WalletSubmitButton(title: presentation.submitTitle, identifier: "safari.authentication.confirm",
                                           isEnabled: presentation.canSubmit, isWorking: presentation.isSaving, action: submit)
            )
            .padding(.bottom, 32)
        }
#else
        ZStack {
            ScrollView {
                VStack(spacing: 0) {
                    WalletScreenTitle(presentation.title)
                    WalletControl(field)
                        .frame(height: max(52, inputHeight))
                        .padding(.horizontal, 16)
                        .padding(.top, 20)
                    WalletSubmitButton(isEnabled: presentation.canSubmit, isWorking: presentation.isSaving, action: submit)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 24)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .opacity(isCovered ? 0 : 1)
            .allowsHitTesting(!isCovered)
            .accessibilityHidden(isCovered)
            if presentation.showsLogo {
                Image("LaunchLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 100, height: 100)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            } else if presentation.isUnavailable {
                WalletStatusScreen(title: Strings.failedToLoad, symbol: "xmark.octagon", actionTitle: Strings.tryAgain, action: retry)
            }
        }
#endif
    }

#if !os(macOS)
    private var isCovered: Bool { presentation.showsLogo || presentation.isUnavailable }
#endif
}

#if !os(macOS)
struct WalletStatusScreen: View {
    let title: String
    let symbol: String
    let actionTitle: String
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 120, weight: .thin))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            WalletSubmitButton(title: actionTitle, isEnabled: isEnabled, action: action)
                .frame(maxWidth: 200)
                .padding(.top, 36)
        }
        .padding(20)
    }
}
#endif

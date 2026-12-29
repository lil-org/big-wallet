import SwiftUI

final class WelcomeViewController: NSViewController, NativeWindowContentRetirement, WalletDefaultAction {
    private var onGetStarted: (() -> Void)?

    init(onGetStarted: @escaping () -> Void) {
        self.onGetStarted = onGetStarted
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        hostWalletScreen {
            WelcomeScreen { [weak self] in self?.submit() }
        }
    }

    func submit() { onGetStarted?() }

    func retire() {
        onGetStarted = nil
    }
}

private struct WelcomeScreen: View {
    let getStarted: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            WalletScreenTitle(Strings.bigWallet)
                .padding(.horizontal, 16)
            Text(Strings.welcomeScreenText)
                .font(.system(size: 21))
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 24)
                .frame(maxHeight: .infinity)
            WalletSubmitButton(title: Strings.getStarted, action: getStarted)
        }
        .padding(.top, 24)
        .padding(.bottom, 32)
    }
}

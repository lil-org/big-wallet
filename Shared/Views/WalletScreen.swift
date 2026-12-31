import SwiftUI

#if os(macOS)
enum WalletWindowSize {
    static let form = CGSize(width: 250, height: 350)
    static let selection = CGSize(width: 250, height: 468)
    static let message = CGSize(width: 250, height: 372)
    static let transaction = CGSize(width: 250, height: 407)
    static let locked = CGSize(width: 360, height: 400)
}

extension NSViewController {
    func hostWalletScreen<Content: View>(size: CGSize = WalletWindowSize.form, @ViewBuilder _ content: () -> Content) {
        let host = NSHostingView(rootView: content())
        host.sizingOptions = []
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        view = container
        host.layoutSubtreeIfNeeded()
    }
}

struct WalletControl<Control: NSView>: NSViewRepresentable {
    let control: Control

    init(_ control: Control) {
        self.control = control
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: control.frame)
        control.frame = container.bounds
        control.autoresizingMask = [.width, .height]
        container.addSubview(control)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        if let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite {
            return CGSize(width: width, height: height)
        }
        return control is NSButton ? control.intrinsicContentSize : nil
    }
}
#else
extension UIViewController {
    func hostWalletScreen<Content: View>(@ViewBuilder _ content: () -> Content) {
        let host = UIHostingController(rootView: content())
        addChild(host)
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

struct WalletControl<Control: UIView>: UIViewRepresentable {
    let control: Control

    init(_ control: Control) {
        self.control = control
    }

    func makeUIView(context: Context) -> Control { control }
    func updateUIView(_ uiView: Control, context: Context) {}
}
#endif

struct WalletScreenTitle: View {
    let title: String
    private let lineLimit: Int?
    private let fontSize: CGFloat

    init(_ title: String, lineLimit: Int? = 2, fontSize: CGFloat = 29) {
        self.title = title
        self.lineLimit = lineLimit
        self.fontSize = fontSize
    }

    var body: some View {
        Text(verbatim: title)
#if os(macOS)
            .font(.system(size: fontSize, weight: .heavy))
            .multilineTextAlignment(.center)
            .lineLimit(lineLimit)
            .minimumScaleFactor(0.62)
            .frame(maxWidth: .infinity)
#else
            .font(.largeTitle.bold())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
#if os(visionOS)
            .padding(.top, 8)
#endif
            .padding(.horizontal, 20)
            .padding(.bottom, 11)
#endif
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("wallet.screen.title")
    }
}

struct WalletLockedScreen: View {
    let unlock: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            Text(Strings.walletLocked)
#if os(macOS)
                .font(.system(size: 22, weight: .medium))
#else
                .font(.title2)
#endif
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Button(Strings.unlock, action: unlock)
#if os(macOS)
                .accessibilityIdentifier("wallet.unlock")
#else
                .font(.headline)
                .accessibilityIdentifier("wallet-unlock")
#endif
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

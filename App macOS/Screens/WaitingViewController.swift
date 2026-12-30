import SwiftUI

@MainActor @Observable
final class WaitingPresentation {
    var title = ""
    var detail: String?
    var isWorking = false
    var canSubmit = true
    var submitTitle = Strings.ok
}

class WaitingViewController: NSViewController, NativeWindowContentRetirement {
    let presentation = WaitingPresentation()
    let actionButton = NSButton()
    private var closeCompletion: (() -> Void)?
    private var retryAction: (() -> Void)?

    init(reason: String, detail: String? = nil, isWorking: Bool = true,
         retryAction: (() -> Void)? = nil, closeCompletion: (() -> Void)? = nil) {
        self.closeCompletion = closeCompletion
        super.init(nibName: nil, bundle: nil)
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .large
        actionButton.target = self
        actionButton.action = #selector(submit)
        actionButton.setAccessibilityIdentifier("wallet.waiting.submit")
        update(reason: reason, detail: detail, isWorking: isWorking, retryAction: retryAction)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        hostWalletScreen {
            WaitingScreen(presentation: presentation, action: actionButton)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if closeCompletion != nil { view.window?.delegate = self }
    }

    func update(reason: String, detail: String? = nil, isWorking: Bool = true, retryAction: (() -> Void)? = nil) {
        guard presentation.canSubmit else { return }
        self.retryAction = retryAction
        presentation.title = reason
        presentation.detail = detail
        presentation.submitTitle = retryAction == nil ? Strings.ok : Strings.tryAgain
        actionButton.title = presentation.submitTitle
        presentation.isWorking = isWorking && retryAction == nil
    }

    @objc func submit() {
        guard isViewLoaded, presentation.canSubmit else { return }
        if let retryAction { retryAction() }
        else { Window.closeWindow(idToClose: view.window?.windowNumber) }
    }

    func retire() {
        closeCompletion = nil
        retryAction = nil
        actionButton.isEnabled = false
        presentation.canSubmit = false
        presentation.detail = nil
        presentation.isWorking = false
    }
}

extension WaitingViewController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        closeCompletion?()
    }
}

private struct WaitingScreen: View {
    let presentation: WaitingPresentation
    let action: NSButton

    private var heading: some View {
        WalletScreenTitle(presentation.title, lineLimit: nil)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var instruction: some View {
        Text(verbatim: presentation.title)
            .font(.title.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("wallet.screen.title")
    }

    var body: some View {
        VStack(spacing: 12) {
            if presentation.detail == nil && !presentation.isWorking {
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 0) {
                        heading
                        Spacer(minLength: 120)
                    }
                    instruction
                    ScrollView { instruction }.id(presentation.title)
                }
                .frame(maxHeight: .infinity)
            } else {
                heading
            }
            if let detail = presentation.detail {
                ScrollView {
                    Text(verbatim: detail)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("wallet.waiting.detail")
                }
                .id(detail)
            }
            if presentation.isWorking {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxHeight: .infinity)
            }
            WalletControl(action)
                .fixedSize()
                .id(presentation.submitTitle)
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 32)
    }
}

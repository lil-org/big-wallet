import SwiftUI
import WalletDomain

@MainActor @Observable
final class ApprovalPresentation {
    var title = ""
    var submitTitle = Strings.ok
    var canSubmit = false
    var attemptID = 0
    var canCancel = true
    var isSending = false
    var selectedCluster: Solana.Cluster?
    var canEditFees = false
    var canAdjustSpeed = false

    let origin = NSTextField(labelWithString: "")
    let details = NSScrollView(frame: NSRect(x: 0, y: 0, width: 190, height: 170))
    let text = NSTextView()

    init() {
        origin.alignment = .center
        origin.textColor = .secondaryLabelColor
        origin.setApprovalOrigin(nil)
        details.hasVerticalScroller = true
        details.autohidesScrollers = true
        details.verticalScroller = WalletActivityScroller()
        details.borderType = .bezelBorder
        text.frame = NSRect(origin: .zero, size: details.contentSize)
        text.autoresizingMask = [.width]
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isEditable = false
        text.isSelectable = true
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.textContainer?.containerSize = NSSize(width: details.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 2, height: 6)
        text.setAccessibilityIdentifier("wallet.approval.details")
        details.documentView = text
    }

    func show(icon: NSAttributedString, name: String, address: String, balance: String? = nil,
              message: String, revealNotice: Bool = false) {
        let body = NSMutableAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)])
        body.append(icon)
        let regular: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        body.append(NSAttributedString(string: " " + name, attributes: regular))
        if name != address {
            body.append(NSAttributedString(string: "\n" + address, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        if let balance, !balance.isEmpty {
            body.append(NSAttributedString(string: "\n" + balance,
                attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        body.append(NSAttributedString(string: "\n\n", attributes: regular))
        let noticeStart = body.length
        body.append(NSAttributedString(string: message, attributes: regular))
        text.textStorage?.setAttributedString(body)
        if revealNotice { text.scrollRangeToVisible(NSRange(location: noticeStart, length: 0)) }
    }

    func clear() {
        origin.setApprovalOrigin(nil)
        text.string = ""
        canSubmit = false
        canCancel = false
        canEditFees = false
        canAdjustSpeed = false
        selectedCluster = nil
    }
}

struct ApprovalScreen: View {
    enum Options {
        case message(SolanaClusterOptions?, select: @MainActor @Sendable (Solana.Cluster?) -> Void)
        case transaction(NSSlider?, edit: () -> Void)
    }

    let presentation: ApprovalPresentation
    let options: Options
    let cancel: () -> Void
    let submit: () -> Void

    private var isTransaction: Bool {
        if case .transaction = options { return true }
        return false
    }

    var submitButton: WalletSubmitButton {
        let attemptID = presentation.attemptID
        let cluster = presentation.selectedCluster
        let enabled = presentation.canSubmit
        return WalletSubmitButton(
            title: presentation.submitTitle, identifier: "safari.approval.approve", isEnabled: enabled
        ) { [presentation, submit] in
            guard enabled, presentation.canSubmit, presentation.attemptID == attemptID,
                  presentation.selectedCluster == cluster else { return }
            submit()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            WalletControl(presentation.origin)
                .frame(height: 16)
                .padding(.horizontal, isTransaction ? 32 : 24)
                .padding(.top, 16)
            WalletScreenTitle(presentation.title, fontSize: isTransaction ? 22 : 29)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, isTransaction ? 8 : 14)
                .padding(.bottom, isTransaction ? 10 : 18)
            WalletControl(presentation.details)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
            if presentation.isSending {
                ProgressView()
                    .controlSize(.large)
                    .frame(height: 58)
            } else {
                optionsView
                WalletDialogActions(
                    canCancel: presentation.canCancel, cancelIdentifier: "safari.approval.reject", cancel: cancel,
                    submit: submitButton
                )
            }
        }
        .padding(.bottom, isTransaction ? 20 : 32)
        .overlay(alignment: .topTrailing) {
            if case let .transaction(_, edit) = options {
                Button(action: edit) {
                    Label(Strings.editFees, systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!presentation.canEditFees)
                .help(Strings.editFees)
                .accessibilityIdentifier("editTransactionFeesButton")
                .padding(3)
            }
        }
    }

    @ViewBuilder private var optionsView: some View {
        switch options {
        case let .message(.some(clusters), select):
            Picker(Strings.selectNetwork, selection: Binding(get: { presentation.selectedCluster }, set: select)) {
                Text(Strings.selectNetwork).tag(nil as Solana.Cluster?)
                ForEach(clusters.clusters, id: \.self) { cluster in
                    Text(clusters.description(for: cluster)).tag(Optional(cluster))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 190)
            .padding(.vertical, 4)
            .disabled(!presentation.canCancel)
            .accessibilityIdentifier("wallet.approval.network")
        case let .transaction(.some(slider), _):
            HStack(spacing: 4) {
                Text("🐢").accessibilityHidden(true)
                WalletControl(slider).frame(width: 112, height: 18)
                Text("🐇").accessibilityHidden(true)
            }
            .opacity(presentation.canAdjustSpeed ? 1 : 0.5)
            .frame(height: 44)
        default:
            Color.clear.frame(height: 30)
        }
    }
}

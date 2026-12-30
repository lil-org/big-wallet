import WalletDomain
import SwiftUI

private final class AccountSelectionButton: NSButton {
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilityValue() -> Any? { NSNumber(value: state == .on) }
    override func isAccessibilityEnabled() -> Bool { isEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
}

final class AccountCellView: NSTableRowView {

    private(set) var selectionButton: NSButton?
    private var toggleSelection: ((AccountCellView) -> Void)?
    private var showsAccountSelection: Bool { toggleSelection != nil }

    let labelView = NSHostingView(rootView: WalletAccountLabel(title: "", image: nil))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        labelView.sizingOptions = []
        addSubview(labelView)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        let inset: CGFloat = 8
        var area = bounds
        if let selectionButton {
            let size = selectionButton.intrinsicContentSize
            let x = rightToLeft ? bounds.minX + 12 : bounds.maxX - size.width - 12
            let checkbox = NSRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            selectionButton.frame = selectionButton.frame(forAlignmentRect: checkbox)
            if rightToLeft { area.origin.x = checkbox.maxX }
            area.size.width = max(0, area.width - size.width - 12)
        }
        labelView.frame = area.insetBy(dx: min(inset, area.width / 2), dy: 0)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        return target.isDescendant(of: labelView) ? self : target
    }

    func setup(account: WalletAccount, walletId: String, isSelected: Bool, isDisabled: Bool,
               toggleSelection: ((AccountCellView) -> Void)? = nil) {
        self.toggleSelection = toggleSelection
        let name = account.name(walletId: walletId)
        let accessibleName = [name, account.coin.name, account.address].compactMap { $0 }.joined(separator: ", ")
        if showsAccountSelection {
            let button = selectionButton ?? makeSelectionButton()
            button.setAccessibilityLabel(accessibleName)
            button.isEnabled = !isDisabled
            button.state = isSelected ? .on : .off
        } else if let selectionButton {
            selectionButton.removeFromSuperview()
            self.selectionButton = nil
        }
        let identifier: String?
#if BW_SAFARI_VM_TESTING
        let address = account.coin == .ethereum ? account.address.lowercased() : account.address
        let selection = isSelected ? "selected" : "unselected"
        identifier = showsAccountSelection ? "safari.approval.account.\(address).\(selection)" : nil
#else
        identifier = nil
#endif
        labelView.rootView = WalletAccountLabel(title: name ?? account.croppedAddress, image: account.image,
            isSelected: isSelected, isDisabled: isDisabled, identifier: identifier, accessibleName: accessibleName)
        layer?.backgroundColor = (isSelected ? NSColor.selectedContentBackgroundColor : NSColor.clear).cgColor
        needsLayout = true
    }

    private func makeSelectionButton() -> NSButton {
        let button = AccountSelectionButton(frame: .zero)
        button.setButtonType(.switch)
        button.title = ""
        button.target = self
        button.action = #selector(toggleAccount)
        button.setAccessibilityElement(true)
        addSubview(button)
        selectionButton = button
        return button
    }

    @objc private func toggleAccount() {
        toggleSelection?(self)
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        showsAccountSelection ? .normal : super.interiorBackgroundStyle
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard showsAccountSelection else {
            super.drawSelection(in: dirtyRect)
            return
        }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let outline = NSBezierPath(rect: bounds.insetBy(dx: 2, dy: 2))
        outline.lineWidth = 2
        outline.stroke()
    }

    func blink() {
        let initialBackgroundColor = backgroundColor
        backgroundColor = .systemBlue.withAlphaComponent(0.4)
        NSAnimationContext.runAnimationGroup { [weak self] context in
            context.duration = 1.2
            context.timingFunction = CAMediaTimingFunction(name: CAMediaTimingFunctionName.easeOut)
            self?.animator().backgroundColor = initialBackgroundColor
        }
    }

}

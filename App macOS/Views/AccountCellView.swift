import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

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

class AccountCellView: NSTableRowView {

    private(set) var selectionButton: NSButton?
    private var toggleSelection: ((AccountCellView) -> Void)?
    private var showsAccountSelection: Bool { toggleSelection != nil }
    
    @IBOutlet weak var addressImageView: NSImageView! {
        didSet {
            addressImageView.wantsLayer = true
            addressImageView.layer?.cornerRadius = 15
            addressImageView.layer?.masksToBounds = true
        }
    }
    @IBOutlet weak var addressTextField: NSTextField!
    @IBOutlet private var walletListCenterX: NSLayoutConstraint!
    
    func setup(account: WalletAccount, walletId: String, isSelected: Bool, isDisabled: Bool,
               toggleSelection: ((AccountCellView) -> Void)? = nil) {
        wantsLayer = true
        self.toggleSelection = toggleSelection
        addressImageView.image = account.image
        let name = account.name(walletId: walletId)
        addressTextField.stringValue = name ?? account.croppedAddress
        if showsAccountSelection {
            let button = selectionButton ?? makeSelectionButton()
            button.setAccessibilityLabel([name, account.coin.name, account.address].compactMap { $0 }.joined(separator: ", "))
            button.isEnabled = !isDisabled
            button.state = isSelected ? .on : .off
        } else if let selectionButton {
            selectionButton.removeFromSuperview()
            self.selectionButton = nil
            walletListCenterX.isActive = true
            addressTextField.lineBreakMode = .byClipping
            addressTextField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
#if BW_SAFARI_VM_TESTING
        let address = account.coin == .ethereum ? account.address.lowercased() : account.address
        let selection = isSelected ? "selected" : "unselected"
        addressTextField.setAccessibilityIdentifier(showsAccountSelection ? "safari.approval.account.\(address).\(selection)" : nil)
        addressTextField.setAccessibilityLabel(account.address)
#endif
        setSelected(isSelected)
        setDisabled(isDisabled)
    }

    private func makeSelectionButton() -> NSButton {
        let button = AccountSelectionButton(frame: .zero)
        button.setButtonType(.switch)
        button.title = ""
        button.target = self
        button.action = #selector(toggleAccount)
        button.setAccessibilityElement(true)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(button)
        walletListCenterX.isActive = false
        addressTextField.lineBreakMode = .byTruncatingMiddle
        addressTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let leadingSpace = leadingAnchor.anchorWithOffset(to: addressImageView.leadingAnchor)
        let trailingSpace = addressTextField.trailingAnchor.anchorWithOffset(to: button.leadingAnchor)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            leadingSpace.constraint(equalTo: trailingSpace),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: addressTextField.trailingAnchor, constant: 8)
        ])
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
    
    private func setDisabled(_ disabled: Bool) {
        addressImageView.alphaValue = disabled ? 0.4 : 1
        addressTextField.alphaValue = disabled ? 0.4 : 1
    }
    
    private func setSelected(_ selected: Bool) {
        layer?.backgroundColor = (selected ? NSColor.selectedContentBackgroundColor : NSColor.clear).cgColor
        addressTextField.textColor = selected ? NSColor.selectedMenuItemTextColor : NSColor.labelColor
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

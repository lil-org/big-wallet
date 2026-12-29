import AppKit

final class WalletActivityScroller: NSScroller {
    var accessibilityInteraction: (() -> Bool)?

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func accessibilityPerformIncrement() -> Bool {
        guard accessibilityInteraction?() == true else { return false }
        return super.accessibilityPerformIncrement()
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard accessibilityInteraction?() == true else { return false }
        return super.accessibilityPerformDecrement()
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        guard accessibilityInteraction?() == true else { return }
        super.setAccessibilityValue(accessibilityValue)
    }
}

final class RightClickTableView: NSTableView {

    func makeScrollView(rowHeight: CGFloat, size: NSSize) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScroller = WalletActivityScroller()
        style = .plain
        headerView = nil
        focusRingType = .none
        allowsColumnReordering = false
        allowsColumnResizing = false
        allowsMultipleSelection = false
        allowsTypeSelect = false
        intercellSpacing = .zero
        self.rowHeight = rowHeight
        frame = NSRect(origin: .zero, size: scroll.contentSize)
        autoresizingMask = [.width]
        let column = NSTableColumn(identifier: .init("account"))
        column.width = frame.width
        column.resizingMask = .autoresizingMask
        addTableColumn(column)
        columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView = self
        return scroll
    }

    weak var menuSource: TableViewMenuSource?
    var keyboardActivation: (() -> Void)?
    private(set) var isHandlingKeyDown = false

    override func keyDown(with event: NSEvent) {
        if activateFromKeyboard(event) { return }
        isHandlingKeyDown = true
        defer { isHandlingKeyDown = false }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, activateFromKeyboard(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func activateFromKeyboard(_ event: NSEvent) -> Bool {
        guard isEnabled,
              [36, 49, 76].contains(event.keyCode),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let keyboardActivation else { return false }
        if !event.isARepeat {
            keyboardActivation()
        }
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point)
        if index >= 0, let menu = menuSource?.menuForRow(index) {
            selectRowIndexes([index], byExtendingSelection: true)
            return menu
        } else {
            return nil
        }
    }

}

@MainActor
protocol TableViewMenuSource: AnyObject {

    func menuForRow(_ row: Int) -> NSMenu?

}

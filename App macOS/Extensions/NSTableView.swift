import SwiftUI

extension NSTableView {
    func reusableRow<Row: NSTableRowView>(_ make: @autoclosure () -> Row) -> Row {
        let identifier = NSUserInterfaceItemIdentifier(String(describing: Row.self))
        if let row = makeView(withIdentifier: identifier, owner: self) as? Row { return row }
        let row = make()
        row.identifier = identifier
        return row
    }

    func walletRow<Content: View>(_ content: Content) -> NSTableRowView {
        let identifier = NSUserInterfaceItemIdentifier(String(describing: Content.self))
        if let row = makeView(withIdentifier: identifier, owner: self) as? HostedTableRow<Content> {
            row.host.rootView = content
            return row
        }
        let row = HostedTableRow(content: content)
        row.identifier = identifier
        return row
    }
}

final class HostedTableRow<Content: View>: NSTableRowView {
    let host: NSHostingView<Content>

    init(content: Content) {
        host = NSHostingView(rootView: content)
        super.init(frame: .zero)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if Content.self == AccountOptionRow.self, super.hitTest(point) != nil { return self }
        return super.hitTest(point)
    }
}

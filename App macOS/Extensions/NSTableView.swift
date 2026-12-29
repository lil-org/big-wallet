import SwiftUI

extension NSTableView {
    func reusableRow<Row: NSTableRowView>(_ make: @autoclosure () -> Row) -> Row {
        let identifier = NSUserInterfaceItemIdentifier(String(describing: Row.self))
        if let row = makeView(withIdentifier: identifier, owner: self) as? Row { return row }
        let row = make()
        row.identifier = identifier
        return row
    }

    func walletRow<Content: View>(_ content: Content, interactive: Bool = false) -> NSTableRowView {
        let identifier = NSUserInterfaceItemIdentifier(String(describing: Content.self))
        if let row = makeView(withIdentifier: identifier, owner: self) as? HostedTableRow<Content> {
            row.interactive = interactive
            row.host.rootView = content
            return row
        }
        let row = HostedTableRow(content: content, interactive: interactive)
        row.identifier = identifier
        return row
    }
}

final class HostedTableRow<Content: View>: NSTableRowView {
    let host: NSHostingView<Content>
    var interactive: Bool

    init(content: Content, interactive: Bool) {
        self.interactive = interactive
        host = NSHostingView(rootView: content)
        super.init(frame: .zero)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return interactive ? hit : self
    }
}

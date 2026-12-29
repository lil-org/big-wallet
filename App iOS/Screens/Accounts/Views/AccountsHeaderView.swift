import SwiftUI

final class AccountsHeaderView: UITableViewHeaderFooterView {
    private(set) var canEdit = false
    private var title = ""
    private var edit: (() -> Void)?

    func configure(title: String, enabled: Bool, edit: (() -> Void)?) {
        self.title = title
        self.edit = edit
        canEdit = enabled && edit != nil
        render()
    }

    func setEditButtonEnabled(_ enabled: Bool) {
        let next = enabled && edit != nil
        guard next != canEdit else { return }
        canEdit = next
        render()
    }

    func editWallet() {
        guard canEdit else { return }
        edit?()
    }

    private func render() {
        let label = title.uppercased()
        let enabled = canEdit
        let hasMenu = edit != nil
        contentConfiguration = UIHostingConfiguration { [weak self] in
            HStack {
                if hasMenu {
                    Button(action: { [weak self] in self?.editWallet() }) {
                        HStack(spacing: 8) {
                            Text(verbatim: label).foregroundStyle(Color(uiColor: .secondaryLabel))
                            Image(systemName: "ellipsis.rectangle").foregroundStyle(.tint)
                        }
                        .frame(minHeight: 36, alignment: .bottomLeading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .disabled(!enabled)
                } else {
                    Text(verbatim: label).foregroundStyle(Color(uiColor: .secondaryLabel))
                }
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .lineLimit(2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .margins(.horizontal, 16)
        .margins(.top, 0)
        .margins(.bottom, 6)
        backgroundConfiguration = .clear()
    }
}

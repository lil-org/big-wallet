import SwiftUI

final class AccountsHeaderView: UITableViewHeaderFooterView {
    private(set) var canEdit = false
    private var title = ""
    private(set) var editWallet: (() -> Void)?

    func configure(title: String, enabled: Bool, edit: (() -> Void)?) {
        self.title = title
        editWallet = edit.map { action in
            { [weak self] in
                guard self?.canEdit == true else { return }
                action()
            }
        }
        canEdit = enabled && edit != nil
        render()
    }

    func setEditButtonEnabled(_ enabled: Bool) {
        let next = enabled && editWallet != nil
        guard next != canEdit else { return }
        canEdit = next
        render()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        editWallet = nil
        canEdit = false
    }

    private func render() {
        let label = title
        let enabled = canEdit
        let action = editWallet
        contentConfiguration = UIHostingConfiguration {
            HStack {
                if let action {
                    Button(action: action) {
                        HStack(spacing: 8) {
                            Text(verbatim: label.uppercased()).foregroundStyle(Color(uiColor: .secondaryLabel))
                            Image(systemName: "ellipsis.rectangle").foregroundStyle(.tint).fixedSize()
                        }
                        .frame(minHeight: 36, alignment: .bottomLeading)
                        .contentShape(Rectangle())
                    }
                    .walletMenuButton()
                    .accessibilityLabel(label)
                    .disabled(!enabled)
                } else {
                    Text(verbatim: label.uppercased()).foregroundStyle(Color(uiColor: .secondaryLabel))
                }
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .lineLimit(1)
            .truncationMode(.middle)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .margins(.horizontal, 16)
        .margins(.top, 0)
        .margins(.bottom, 6)
        backgroundConfiguration = .clear()
    }
}

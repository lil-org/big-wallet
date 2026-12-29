import SwiftUI

@MainActor
final class WalletActivityTableView: UITableView {
    var accessibilityInteraction: (() -> Bool)?

    init() {
        super.init(frame: .zero, style: .grouped)
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        estimatedRowHeight = 50
        register(UITableViewCell.self, forCellReuseIdentifier: "account")
        register(AccountsHeaderView.self, forHeaderFooterViewReuseIdentifier: "wallet")
    }

    required init?(coder: NSCoder) { nil }

    func accountCell<Content: View>(at index: IndexPath, separatorInset: CGFloat,
                                    @ViewBuilder content: (UITableViewCell) -> Content) -> UITableViewCell {
        let cell = dequeueReusableCell(withIdentifier: "account", for: index)
        cell.separatorInset = UIEdgeInsets(top: 0, left: separatorInset, bottom: 0, right: 0)
        let row = content(cell)
        cell.contentConfiguration = UIHostingConfiguration { row }.margins(.all, 0)
        return cell
    }

    func walletHeader() -> AccountsHeaderView? {
        dequeueReusableHeaderFooterView(withIdentifier: "wallet") as? AccountsHeaderView
    }

    private struct Header: Equatable {
        let title: String
        let status: WalletListStatus?
        let showsNameFailure: Bool
    }

    private var header: Header?
    private var lastTitleWidth: CGFloat = 0

    func installWalletTitle(_ title: String, status: WalletListStatus? = nil, showsNameFailure: Bool = false,
                            retry: @escaping () -> Void = {}) {
        let next = Header(title: title, status: status, showsNameFailure: showsNameFailure)
        guard header != next else { return }
        if header == nil {
            registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (table: WalletActivityTableView, _) in
                table.lastTitleWidth = 0
                table.setNeedsLayout()
            }
        }
        header = next
        let headerView = UIHostingConfiguration {
            WalletTableTitle(title: title, status: status, showsNameFailure: showsNameFailure, retry: retry)
        }.margins(.all, 0).makeContentView()
        lastTitleWidth = 0
        tableHeaderView = headerView
        setNeedsLayout()
    }

    override func layoutSubviews() {
        if let headerView = tableHeaderView, bounds.width > 0, lastTitleWidth != bounds.width {
            lastTitleWidth = bounds.width
            let size = headerView.systemLayoutSizeFitting(CGSize(width: bounds.width, height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
            headerView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: ceil(size.height))
            tableHeaderView = headerView
        }
        super.layoutSubviews()
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard accessibilityInteraction?() == true else { return false }
        return super.accessibilityScroll(direction)
    }
}

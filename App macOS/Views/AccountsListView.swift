import WalletDomain
import WalletAuthority
import WalletNetworking
import Cocoa

final class AccountsListView: NSView {
    @IBOutlet weak var addButton: NSButton!
    @IBOutlet weak var secondaryButton: NSButton!
    @IBOutlet weak var primaryButton: NSButton!
    @IBOutlet weak var bottomButtonsStackView: NSStackView!
    @IBOutlet private weak var bottomButtonsWidthConstraint: NSLayoutConstraint!
    @IBOutlet weak var accountsListBottomConstraint: NSLayoutConstraint!
    @IBOutlet private weak var accountsListRegionHeightConstraint: NSLayoutConstraint!
    @IBOutlet private var accountsListTopConstraint: NSLayoutConstraint!
    @IBOutlet weak var titleLabelTopConstraint: NSLayoutConstraint!
    @IBOutlet weak var websiteNameStackView: NSStackView!
    @IBOutlet weak var websiteNameLabel: NSTextField!
    @IBOutlet weak var networkButton: NSButton!
    @IBOutlet weak var titleLabel: NSTextField!
    @IBOutlet weak var tableView: RightClickTableView!

    private(set) var loadStatusView: NSStackView?
    private(set) var loadRetryButton: NSButton?
    private var loadStatusLabel: NSTextField?
    private var loadSpinner: NSProgressIndicator?
    private var retryLoad: (() -> Void)?
    private var loadStatusBottomConstraint: NSLayoutConstraint?

    func updateSelectionButtonLayout() {
        let stack = bottomButtonsStackView!
        let networkWidth = networkButton.isHidden ? 0 : networkButton.fittingSize.width + stack.spacing
        let rowWidth = secondaryButton.intrinsicContentSize.width + stack.spacing + networkWidth + primaryButton.intrinsicContentSize.width
        let vertical = ceil(rowWidth) > bounds.width + bottomButtonsWidthConstraint.constant
        let orientation: NSUserInterfaceLayoutOrientation = vertical ? .vertical : .horizontal
        if stack.orientation != orientation {
            stack.orientation = orientation
            stack.alignment = vertical ? .centerX : .top
        }

        let extraHeight = vertical ? max(0, ceil(stack.fittingSize.height - primaryButton.intrinsicContentSize.height)) : 0
        let bottomInset = 62 + extraHeight
        if accountsListBottomConstraint.constant != bottomInset {
            let availableHeight = accountsListRegionHeightConstraint.constant + accountsListBottomConstraint.constant
            accountsListRegionHeightConstraint.constant = availableHeight - bottomInset
            accountsListBottomConstraint.constant = bottomInset
        }
    }

    func updateLoadState(_ manager: WalletsManager, isLoading: Bool, isCreating: Bool = false,
                         offersRecovery: Bool = false, retry: @escaping () -> Void) {
        if loadStatusView == nil {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            let label = NSTextField(wrappingLabelWithString: "")
            label.alignment = .center
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .vertical)
            let button = NSButton(title: Strings.tryAgain, target: self, action: #selector(retryWalletLoad))
            button.bezelStyle = .rounded
            button.setAccessibilityIdentifier("wallet-load-retry")
            let status = NSStackView(views: [spinner, label, button])
            status.orientation = .horizontal
            status.alignment = .centerY
            status.spacing = 8
            status.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
            status.translatesAutoresizingMaskIntoConstraints = false
            status.wantsLayer = true
            status.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            addSubview(status)
            if let scroll = tableView.enclosingScrollView {
                loadStatusBottomConstraint = status.bottomAnchor.constraint(equalTo: scroll.topAnchor)
                NSLayoutConstraint.activate([
                    status.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: accountsListTopConstraint.constant),
                    status.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
                    status.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
                ])
            }
            loadStatusView = status
            loadRetryButton = button
            loadStatusLabel = label
            loadSpinner = spinner
        }
        retryLoad = retry
        let failed: Bool
        switch manager.loadState {
        case .failed: failed = true
        case .idle, .loading, .ready: failed = false
        }
        let hidden = manager.isStoreReady && !isCreating
        let canRetry = failed && !isLoading && !isCreating
        loadStatusView?.isHidden = hidden
        loadStatusLabel?.stringValue = offersRecovery ? Strings.walletRecoveryAvailable : (canRetry ? Strings.failedToLoad : Strings.loading)
        loadRetryButton?.isHidden = !failed
        loadRetryButton?.isEnabled = canRetry
        loadSpinner?.isHidden = canRetry || hidden
        if canRetry || hidden { loadSpinner?.stopAnimation(nil) }
        else { loadSpinner?.startAnimation(nil) }
        if hidden {
            loadStatusBottomConstraint?.isActive = false
            accountsListTopConstraint.isActive = true
        } else {
            accountsListTopConstraint.isActive = false
            loadStatusBottomConstraint?.isActive = true
        }
    }

    @objc private func retryWalletLoad() { retryLoad?() }

    static func load() -> AccountsListView {
        var objects: NSArray?
        let nib = NSNib(nibNamed: "AccountsListView", bundle: .main)!
        precondition(nib.instantiate(withOwner: nil, topLevelObjects: &objects))
        return objects!.compactMap { $0 as? AccountsListView }.first!
    }
}

enum WalletAccountListRow: Equatable {
    case mnemonicWalletHeader(WalletSnapshot)
    case privateKeyWalletsHeader
    case account(wallet: WalletSnapshot, account: WalletAccount)

    var wallet: WalletSnapshot? {
        switch self {
        case .mnemonicWalletHeader(let wallet), .account(let wallet, _): wallet
        case .privateKeyWalletsHeader: nil
        }
    }

    var account: WalletAccount? {
        guard case .account(_, let account) = self else { return nil }
        return account
    }

    static func makeRows(wallets: [WalletSnapshot]) -> [Self] {
        var rows = [Self]()
        var privateKeys = [Self]()
        for wallet in wallets {
            if wallet.isMnemonic {
                rows.append(.mnemonicWalletHeader(wallet))
                rows.append(contentsOf: wallet.accounts.map { .account(wallet: wallet, account: $0) })
            } else if let account = wallet.accounts.first {
                privateKeys.append(.account(wallet: wallet, account: account))
            }
        }
        if !privateKeys.isEmpty {
            rows.append(.privateKeyWalletsHeader)
            rows.append(contentsOf: privateKeys)
        }
        return rows
    }
}

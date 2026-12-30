import AppKit
import WalletDomain
import WalletAuthority

@MainActor
protocol AccountsHeaderDelegate: AnyObject {

    func didClickEditAccounts(sender: NSTableRowView)
    func didClickShowSecretWords(sender: NSTableRowView)
    func didClickRemoveWallet(sender: NSTableRowView)
    func didClickEditName(sender: NSTableRowView)

}

final class AccountsHeaderRowView: NSTableRowView {

    private weak var headerDelegate: AccountsHeaderDelegate?
    private(set) var wallet: WalletSnapshot?
    private var hasName = false
    private var canEditAccounts = false
    private var canExport = false
    private var canRename = false

    let titleButton = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleButton.target = self
        titleButton.action = #selector(showMenu)
        titleButton.bezelStyle = .inline
        titleButton.isBordered = false
        titleButton.contentTintColor = .secondaryLabelColor
        titleButton.imagePosition = .imageTrailing
        titleButton.font = .systemFont(ofSize: 11, weight: .semibold)
        titleButton.lineBreakMode = .byTruncatingMiddle
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        let menu = NSMenu()
        titleButton.menu = menu
        menu.delegate = self
        addSubview(titleButton)
        NSLayoutConstraint.activate([
            titleButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleButton.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            titleButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelMenuTracking()
        wallet = nil
        headerDelegate = nil
        titleButton.title = ""
        titleButton.setAccessibilityLabel(nil)
        titleButton.image = nil
        titleButton.isEnabled = false
    }

    @objc func showMenu() {
        guard let wallet, let menu = titleButton.menu, headerDelegate != nil else { return }
        menu.removeAllItems()
        menu.autoenablesItems = false

        func add(_ title: String, action: Selector, enabled: Bool) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = wallet
            item.isEnabled = enabled
        }

        add(Strings.editAccounts, action: #selector(didClickEditAccounts), enabled: canEditAccounts)
        menu.addItem(.separator())
        add(hasName ? Strings.editName : Strings.setName, action: #selector(didClickEditName), enabled: canRename)
        menu.addItem(.separator())
        add(Strings.showSecretWords, action: #selector(didClickShowSecretWords), enabled: canExport)
        add(Strings.removeWallet, action: #selector(didClickRemoveWallet), enabled: canEditAccounts)

        let origin = NSPoint(x: titleButton.frame.maxX, y: titleButton.frame.maxY)
        menu.popUp(positioning: nil, at: origin, in: self)
    }

    func setup(wallet: WalletSnapshot?, delegate: AccountsHeaderDelegate? = nil,
               canEditAccounts: Bool = false, canExport: Bool = false, canRename: Bool = false) {
        self.wallet = wallet
        self.canEditAccounts = canEditAccounts
        self.canExport = canExport
        self.canRename = canRename
        headerDelegate = delegate
        let name = wallet.flatMap { ApplicationServices.shared.metadata.getWalletName(wallet: $0) }
        hasName = name != nil
        titleButton.title = name ?? (wallet == nil ? Strings.privateKeyWallets : Strings.multicoinWallet)
        titleButton.setAccessibilityLabel(titleButton.title)
        titleButton.isEnabled = wallet != nil && delegate != nil
        titleButton.image = titleButton.isEnabled ? NSImage(systemSymbolName: "ellipsis.rectangle", accessibilityDescription: nil) : nil
    }

    func cancelMenuTracking() {
        titleButton.menu?.cancelTrackingWithoutAnimation()
    }

    private func isCurrent(_ item: NSMenuItem) -> Bool {
        guard item.isEnabled, item.target === self, let source = item.representedObject as? WalletSnapshot else { return false }
        return wallet?.hasSameAccountSource(as: source) == true
    }

    @objc private func didClickEditName(_ item: NSMenuItem) {
        guard canRename, isCurrent(item) else { return }
        headerDelegate?.didClickEditName(sender: self)
    }

    @objc private func didClickEditAccounts(_ item: NSMenuItem) {
        guard canEditAccounts, isCurrent(item) else { return }
        headerDelegate?.didClickEditAccounts(sender: self)
    }

    @objc private func didClickShowSecretWords(_ item: NSMenuItem) {
        guard canExport, isCurrent(item) else { return }
        headerDelegate?.didClickShowSecretWords(sender: self)
    }

    @objc private func didClickRemoveWallet(_ item: NSMenuItem) {
        guard canEditAccounts, isCurrent(item) else { return }
        headerDelegate?.didClickRemoveWallet(sender: self)
    }

}

extension AccountsHeaderRowView: NSMenuDelegate {

    func menuDidClose(_ menu: NSMenu) {
        menu.removeAllItems()
    }

}

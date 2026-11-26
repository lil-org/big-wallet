import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

@MainActor
protocol AccountsHeaderDelegate: AnyObject {
    
    func didClickEditAccounts(sender: NSTableRowView)
    func didClickShowSecretWords(sender: NSTableRowView)
    func didClickRemoveWallet(sender: NSTableRowView)
    func didClickEditName(sender: NSTableRowView)
    
}

class AccountsHeaderRowView: NSTableRowView {
    
    private weak var headerDelegate: AccountsHeaderDelegate?
    private var walletName: String?
    private var canEditAccounts = false
    private var canExport = false
    private var canRename = false
    
    @IBOutlet weak var titleButton: NSButton! {
        didSet {
            let menu = NSMenu()
            titleButton.menu = menu
            menu.delegate = self
        }
    }
    
    @IBAction func titleButtonTapped(_ sender: NSButton) {
        guard headerDelegate != nil else { return }
        let menu = sender.menu
        menu?.autoenablesItems = false
        
        let editAccountsItem = NSMenuItem(title: Strings.editAccounts, action: #selector(didClickEditAccounts), keyEquivalent: "")
        
        let nameItemTitle = walletName == nil ? Strings.setName : Strings.editName
        let editNameItem = NSMenuItem(title: nameItemTitle, action: #selector(didClickEditName), keyEquivalent: "")
        let showSecretWordsItem = NSMenuItem(title: Strings.showSecretWords, action: #selector(didClickShowSecretWords), keyEquivalent: "")
        let removeWalletItem = NSMenuItem(title: Strings.removeWallet, action: #selector(didClickRemoveWallet), keyEquivalent: "")
        
        editAccountsItem.target = self
        editNameItem.target = self
        showSecretWordsItem.target = self
        removeWalletItem.target = self
        editAccountsItem.isEnabled = canEditAccounts
        editNameItem.isEnabled = canRename
        showSecretWordsItem.isEnabled = canExport
        removeWalletItem.isEnabled = canEditAccounts
        
        menu?.addItem(editAccountsItem)
        menu?.addItem(.separator())
        menu?.addItem(editNameItem)
        menu?.addItem(.separator())
        menu?.addItem(showSecretWordsItem)
        menu?.addItem(removeWalletItem)
        
        var origin = sender.frame.origin
        origin.x += sender.frame.width
        origin.y += sender.frame.height
        menu?.popUp(positioning: nil, at: origin, in: self)
    }
    
    func setup(walletName: String?, multicoinWallet: Bool, delegate: AccountsHeaderDelegate?, canEditAccounts: Bool = false, canExport: Bool = false, canRename: Bool = false) {
        self.walletName = walletName
        self.canEditAccounts = canEditAccounts
        self.canExport = canExport
        self.canRename = canRename
        headerDelegate = delegate
        if multicoinWallet {
            if let name = walletName {
                titleButton.title = name
            } else {
                titleButton.title = Strings.multicoinWallet
            }
            titleButton.isEnabled = delegate != nil
            titleButton.image = delegate == nil ? nil : Images.multicoinWalletPreferences
        } else {
            titleButton.title = Strings.privateKeyWallets
            titleButton.isEnabled = false
            titleButton.image = nil
        }
    }
    
    func cancelMenuTracking() {
        titleButton.menu?.cancelTrackingWithoutAnimation()
    }

    @objc private func didClickEditName() {
        headerDelegate?.didClickEditName(sender: self)
    }
    
    @objc private func didClickEditAccounts() {
        headerDelegate?.didClickEditAccounts(sender: self)
    }
    
    @objc private func didClickShowSecretWords() {
        headerDelegate?.didClickShowSecretWords(sender: self)
    }
    
    @objc private func didClickRemoveWallet() {
        headerDelegate?.didClickRemoveWallet(sender: self)
    }
    
}

extension AccountsHeaderRowView: NSMenuDelegate {
    
    func menuDidClose(_ menu: NSMenu) {
        menu.removeAllItems()
    }
    
}

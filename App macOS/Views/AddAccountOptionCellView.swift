import WalletDomain
import WalletAuthority
import WalletNetworking
// ∅ 2026 lil org

import Cocoa

class AddAccountOptionCellView: NSTableRowView {

    @IBOutlet weak var titleLabel: NSTextField!
    
    func setup(title: String, isEnabled: Bool = true) {
        titleLabel.stringValue = title
        titleLabel.textColor = isEnabled ? .labelColor : .disabledControlTextColor
        setAccessibilityEnabled(isEnabled)
    }
    
}

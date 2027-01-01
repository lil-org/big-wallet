import Foundation
import WalletDomain

public struct WalletListSnapshot: Sendable {
    public let loadState: WalletsManager.LoadState
    public var wallets: [WalletSnapshot] { inventory.wallets }
    public let isStoreReady: Bool
    public let offersRecovery: Bool
    public var isAvailable: Bool { isStoreReady || offersRecovery }

    struct Check: Sendable {
        let wallet: WalletSnapshot
        let sourceDigest: Data
        let result: WalletSnapshotValidation.Verification
    }

    private let inventory: WalletInventory
    private let isRecoveryInventory: Bool
    private let checks: [String: Check]
    private let permitsPublicActions: Bool

    init(loadState: WalletsManager.LoadState, published: WalletRepository.State?, current: WalletStoreValidity.Snapshot) {
        self.loadState = loadState
        isStoreReady = loadState == .ready && current.isValid
        checks = current.verification.listChecks
        isRecoveryInventory = current.recovery != nil
        offersRecovery = loadState == .failed(.corrupt) && current.hasRecoveryWallets
        if let recovery = current.recovery {
            inventory = recovery
        } else if let corruptionRevision = current.lastCorruptionRevision,
                  (published?.revision ?? 0) <= corruptionRevision {
            inventory = WalletInventory()
        } else {
            inventory = published?.inventory ?? WalletInventory()
        }
        let allowsPublicActions = published.map {
            $0.revision > current.obsoleteInventoryThrough && $0.revision >= current.lastMutationRevision &&
                $0.externalChangeRevision == current.externalChangeRevision
        } ?? false
        permitsPublicActions = current.hasRecoveryWallets || allowsPublicActions
    }

    func verification(of wallet: WalletSnapshot) -> WalletSnapshotValidation.Verification? {
#if os(iOS) || os(visionOS)
        guard let check = checks[wallet.id], check.wallet.matchesDisplayedWallet(wallet) else { return nil }
        if isRecoveryInventory, inventory.byID[wallet.id]?.sourceDigest != check.sourceDigest { return nil }
        return check.result
#else
        .verified
#endif
    }

    public func isWalletUnreadable(_ wallet: WalletSnapshot) -> Bool {
        switch verification(of: wallet) {
        case .unreadable, .ownershipMismatch: true
        default: false
        }
    }

    public func needsWalletCheck(_ wallet: WalletSnapshot) -> Bool {
        !wallet.accounts.isEmpty && verification(of: wallet) == nil
    }

    public func exceedsAutomaticVerificationLimit(_ wallet: WalletSnapshot) -> Bool {
        verification(of: wallet) == .overBudget
    }

    func contains(_ wallet: WalletSnapshot) -> Bool {
        inventory.byID[wallet.id]?.wallet.matchesDisplayedWallet(wallet) == true
    }

    public func canEdit(_ wallet: WalletSnapshot) -> Bool {
        isStoreReady && contains(wallet) && (wallet.accounts.isEmpty || verification(of: wallet) == .verified)
    }

    public func canRename(_ wallet: WalletSnapshot, account: WalletAccount? = nil) -> Bool {
        isAvailable && inventory.byID[wallet.id]?.wallet.matchesRenameTarget(wallet, account: account) == true
    }

    public func canExport(_ wallet: WalletSnapshot) -> Bool {
        guard isAvailable, contains(wallet) else { return false }
        if offersRecovery { return !wallet.accounts.isEmpty || wallet.isMnemonic }
        return !wallet.accounts.isEmpty && !isWalletUnreadable(wallet) &&
            checks[wallet.id]?.wallet.matchesDisplayedWallet(wallet) != false
    }

    public func canUsePublicAccount(_ account: WalletAccount, wallet: WalletSnapshot) -> Bool {
        guard permitsPublicActions, verification(of: wallet) == .verified,
              let current = inventory.byID[wallet.id]?.wallet else { return false }
        return current.hasSameAccountSource(as: wallet) && current.hasAccountMatching(account)
    }
}

extension WalletSnapshot {
    func matchesRenameTarget(_ original: Self, account: WalletAccount?) -> Bool {
        guard encryptedMaterialDigest != nil, hasSameAccountSource(as: original) else { return false }
        guard let account else { return true }
        return original.hasAccountMatching(account) && hasAccountMatching(account)
    }
}

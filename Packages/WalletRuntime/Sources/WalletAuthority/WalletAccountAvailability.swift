import Foundation
import Synchronization
import WalletDomain
import WalletStorageSupport

final class WalletAccountAvailabilityLease: Sendable {
    private let validate: @Sendable () -> Bool
    private let releaseAction: @Sendable () -> Void
    private let active = Mutex(true)

    init(validate: @escaping @Sendable () -> Bool, release: @escaping @Sendable () -> Void = {}) {
        self.validate = validate
        releaseAction = release
    }

    var isValid: Bool {
        !Task.isCancelled && active.withLock { $0 } && validate() && active.withLock { $0 } && !Task.isCancelled
    }

    func release() {
        let shouldRelease = active.withLock { active in
            guard active else { return false }
            active = false
            return true
        }
        if shouldRelease { releaseAction() }
    }

    deinit { release() }
}

final class WalletAccountAvailability: Sendable {
    enum AcquisitionError: Error { case busy }

    typealias Acquire = @Sendable (Set<WalletAccountDescriptor>) throws(AcquisitionError) -> WalletAccountAvailabilityLease?
    typealias AcquireNetwork = @Sendable (EthereumNetwork) throws(AcquisitionError) -> WalletAccountAvailabilityLease?

    static func acquireNetwork(_ reviewed: EthereumNetwork, lock: AuthorityFileLock,
                               current: () -> EthereumNetwork?) throws(AcquisitionError) -> WalletAccountAvailabilityLease? {
        guard let acquired = try? lock.tryAcquire() else { return nil }
        guard acquired else { throw .busy }
        guard current()?.hasSameRoute(as: reviewed) == true else {
            lock.release()
            return nil
        }
        return WalletAccountAvailabilityLease(validate: { lock.heldFileMetadata != nil }, release: lock.release)
    }

    private let source = Mutex<Acquire?>(nil)

    func bind(_ acquire: @escaping Acquire) {
        source.withLock {
            precondition($0 == nil)
            $0 = acquire
        }
    }

    func acquire(_ accounts: Set<WalletAccountDescriptor>) throws(AcquisitionError) -> WalletAccountAvailabilityLease? {
        guard !Task.isCancelled, let acquire = source.withLock({ $0 }) else { return nil }
        return try acquire(accounts)
    }

    static func vault(_ vault: SafariApprovalVault) -> Acquire {
        { accounts throws(AcquisitionError) in
            guard !Task.isCancelled else { return nil }
            let coordination: SafariApprovalVault.CoordinationLease?
            do { coordination = try vault.tryAcquireCoordinationLease() }
            catch { return nil }
            guard let coordination else { throw .busy }
            guard let lease = vault.accountAvailabilityLease(for: accounts, coordinationLease: coordination) else {
                coordination.release()
                return nil
            }
            return lease
        }
    }

    static func keychain(_ keychain: Keychain, observing validity: WalletStoreValidity? = nil) -> Acquire {
        { accounts in
            WalletAccountAvailabilityLease(validate: {
                for (walletID, selected) in Dictionary(grouping: accounts, by: \.walletID) {
                    guard let data = try? keychain.checkedRecord(walletID: walletID, expectedDigest: nil, observing: validity).data,
                          let wallet = WalletContainer(validating: walletID, data: data),
                          selected.allSatisfy({ descriptor in
                              wallet.accounts.contains { descriptor.matches(walletID: walletID, account: $0) }
                          }) else { return false }
                }
                return true
            })
        }
    }
}

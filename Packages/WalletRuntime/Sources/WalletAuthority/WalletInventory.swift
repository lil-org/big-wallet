import CryptoKit
import Foundation
import Security
import Synchronization
import WalletDomain

struct WalletSourceChange: Sendable {
    let walletIDs: Set<String>
    let credentialChanged: Bool
    let foundCorruption: Bool

    static let credential = Self(walletIDs: [], credentialChanged: true, foundCorruption: false)
    static let corrupt = Self(walletIDs: [], credentialChanged: false, foundCorruption: true)

    static func wallets(_ ids: Set<String>) -> Self {
        Self(walletIDs: ids, credentialChanged: false, foundCorruption: false)
    }

    var affectsAllWallets: Bool { credentialChanged || foundCorruption }
    var isEmpty: Bool { !affectsAllWallets && walletIDs.isEmpty }

    func union(_ other: Self) -> Self {
        Self(walletIDs: walletIDs.union(other.walletIDs),
             credentialChanged: credentialChanged || other.credentialChanged,
             foundCorruption: foundCorruption || other.foundCorruption)
    }
}

enum WalletRecordCheck: Sendable {
    case current, changed(WalletRecordChange), unavailable
}

enum WalletRecordChange: Error, Equatable {
    case missing
    case replacement(Data)
    case credential
    case corrupt

    func affectedSource(walletID: String) -> WalletSourceChange {
        switch self {
        case .missing, .replacement: .wallets([walletID])
        case .credential: .credential
        case .corrupt: .corrupt
        }
    }

    func matches(_ version: WalletRecordVersion?) -> Bool {
        switch self {
        case .missing: version == nil
        case .replacement(let digest): version?.sourceDigest == digest
        case .credential, .corrupt: false
        }
    }
}

struct WalletRecordFailure: Error {
    let walletID: String
    let change: WalletRecordChange
    let reason: any Error

    init(_ walletID: String, _ change: WalletRecordChange, reason: any Error = WalletsManager.Error.keychainAccessFailure) {
        self.walletID = walletID
        self.change = change
        self.reason = reason
    }
}

extension Keychain {
    func checkedRecord(walletID: String, expectedDigest: Data?,
                       observing store: WalletStoreValidity?, refresh: WalletStoreValidity.Refresh = .automatic) throws -> (data: Data, digest: Data) {
        let read = store?.beginRecordRead(walletID)
        let data: Data
        do { data = try readWalletRecord(id: walletID) }
        catch let change as WalletRecordChange {
            read?.confirm(change, refresh: refresh)
            let reason: WalletsManager.Error
            if case .corrupt = change { reason = .unreadableBackup } else { reason = .keychainAccessFailure }
            throw WalletRecordFailure(walletID, change, reason: reason)
        }
        let digest = Data(SHA256.hash(data: data))
        read?.confirm(.replacement(digest), refresh: refresh)
        if let expectedDigest, digest != expectedDigest { throw WalletRecordFailure(walletID, .replacement(digest)) }
        return (data, digest)
    }

    func requiredWalletData(id: String, missing: any Error, observing validity: WalletStoreValidity,
                            refresh: WalletStoreValidity.Refresh = .caller) throws -> Data {
        do {
            return try checkedRecord(walletID: id, expectedDigest: nil, observing: validity, refresh: refresh).data
        } catch let failure as WalletRecordFailure {
            switch failure.change {
            case .missing: throw WalletRecordFailure(id, .missing, reason: missing)
            case .corrupt: throw WalletRecordFailure(id, .corrupt, reason: WalletCredentialError.failedToRead(errSecDecode))
            default: throw failure
            }
        }
    }

    func readWallet(matchingMaterialOf expected: WalletSnapshot, observing store: WalletStoreValidity) throws -> WalletContainer {
        guard let material = expected.encryptedMaterialDigest else { throw WalletsManager.Error.invalidInput }
        let read = store.beginRecordRead(expected.id)
        do {
            let data = try readWalletRecord(id: expected.id)
            guard let wallet = WalletContainer(validating: expected.id, data: data) else { throw WalletRecordChange.corrupt }
            let observed = WalletRecordChange.replacement(Data(SHA256.hash(data: data)))
            guard wallet.isMnemonic == expected.isMnemonic, wallet.encryptedMaterialDigest == material else { throw observed }
            read.confirm(observed, refresh: .automatic)
            return wallet
        } catch let change as WalletRecordChange {
            read.confirm(change, refresh: .caller)
            throw change
        }
    }
}

extension WalletSnapshot {
    func matchesDisplayedWallet(_ other: Self) -> Bool {
        encryptedMaterialDigest != nil && hasSameAccountSource(as: other) && accounts == other.accounts
    }
}

// Equal bytes reuse the same instance across consecutive loads. Restoring old bytes creates a new version.
final class WalletRecordVersion: Equatable, Sendable {
    let wallet: WalletSnapshot
    let sourceDigest: Data
    private let retired = Mutex(false)

    var isCurrent: Bool { !retired.withLock { $0 } }
    func retire() { retired.withLock { $0 = true } }

    init(wallet: WalletSnapshot, sourceDigest: Data) {
        self.wallet = wallet
        self.sourceDigest = sourceDigest
    }

    static func == (lhs: WalletRecordVersion, rhs: WalletRecordVersion) -> Bool {
        lhs === rhs || (lhs.wallet.id == rhs.wallet.id && lhs.sourceDigest == rhs.sourceDigest)
    }
}

struct WalletRecord {
    let wallet: WalletContainer
    let data: Data
    let version: WalletRecordVersion

    var snapshot: WalletSnapshot { version.wallet }
    var digest: Data { version.sourceDigest }

    init(_ wallet: WalletContainer, _ data: Data, previous: WalletRecordVersion? = nil) {
        self.wallet = wallet
        self.data = data
        let digest = Data(SHA256.hash(data: data))
        if let previous, previous.isCurrent, previous.wallet.id == wallet.id, previous.sourceDigest == digest {
            version = previous
        } else {
            version = WalletRecordVersion(wallet: WalletSnapshot(wallet), sourceDigest: digest)
        }
    }
}

struct WalletInventory: Equatable, Sendable {
    let wallets: [WalletSnapshot]
    let byID: [String: WalletRecordVersion]

    var hasCurrentVersions: Bool { byID.values.allSatisfy(\.isCurrent) }

    init(_ records: [WalletRecord] = [], orderedIDs: [String]? = nil) {
        let index = Dictionary(uniqueKeysWithValues: records.lazy.map { ($0.wallet.id, $0.version) })
        byID = index
        if let orderedIDs, orderedIDs.count == records.count,
           !orderedIDs.elementsEqual(records.lazy.map { $0.wallet.id }), Set(orderedIDs) == Set(index.keys) {
            wallets = orderedIDs.compactMap { index[$0]?.wallet }
        } else {
            wallets = records.map(\.snapshot)
        }
    }

    init(recovery: [WalletRecordVersion]) {
        wallets = recovery.map(\.wallet)
        byID = Dictionary(uniqueKeysWithValues: recovery.lazy.map { ($0.wallet.id, $0) })
    }
}

enum WalletCredentialVersion: Equatable, Sendable {
    case missing
    case present(Data)
}

struct WalletInventoryRead {
    let baseline: WalletStoreValidity.Snapshot
    private var previous: WalletInventory { baseline.inventory }
    var observed: UInt64 { baseline.externalChangeRevision }
    private(set) var credentialVersion: WalletCredentialVersion?
    var verification: WalletStoreValidity.Verification?
    private(set) var records = [WalletRecord]()
    private(set) var enumeratedIDs: Set<String>?
    private(set) var corruptIDs = Set<String>()
    private(set) var changedIDs = Set<String>()
    private(set) var hasChanges = false
    private(set) var ambiguousIDs = false
    var foundCorruption: Bool { ambiguousIDs || !corruptIDs.isEmpty }
    private(set) var inventory: WalletInventory?

    init(baseline: WalletStoreValidity.Snapshot) {
        self.baseline = baseline
    }

    var credentialChanged: Bool {
        guard let credentialVersion else { return false }
        return credentialVersion != baseline.verification.credential
    }

    var affectedWallets: WalletSourceChange {
        WalletSourceChange(walletIDs: changedIDs,
                           credentialChanged: credentialVersion == .missing || (credentialChanged && baseline.verification.credential != nil),
                           foundCorruption: false)
    }

    var change: WalletSourceChange { foundCorruption ? affectedWallets.union(.corrupt) : affectedWallets }

    var retiredWalletIDs: Set<String> {
        Set(baseline.inventory.byID.compactMap { $0.value.isCurrent ? nil : $0.key })
    }

    var hasInventoryChanges: Bool {
        foundCorruption || !changedIDs.isEmpty || (inventory != nil && hasChanges)
    }

    var hasObservation: Bool { hasInventoryChanges || (inventory != nil && credentialChanged) }

    fileprivate var recordObservations: WalletStoreValidity.Confirmations {
        var observed = WalletStoreValidity.Confirmations(walletIDs: enumeratedIDs, ambiguousIDs: ambiguousIDs)
        for record in records { observed.records[record.wallet.id] = .replacement(record.digest) }
        for id in corruptIDs { observed.records[id] = .corrupt }
        return observed
    }

    mutating func credential(from keychain: Keychain) throws -> SecretBytes? {
        guard let password = try keychain.readPasswordSecret() else {
            credentialVersion = .missing
            return nil
        }
        credentialVersion = .present(try password.sha256Digest())
        return password
    }

    mutating func scan(_ keychain: Keychain, invalidate: (UInt64) -> Void,
                       checkCancellation: () throws -> Void) throws {
        try checkCancellation()
        let walletIDs = try keychain.readAllWalletIDs()
        let ids = Set(walletIDs)
        guard ids.count == walletIDs.count else {
            ambiguousIDs = true
            invalidate(baseline.inventoryRevision)
            throw WalletsManager.LoadFailure.corrupt
        }
        enumeratedIDs = ids
        hasChanges = !walletIDs.elementsEqual(previous.wallets.lazy.map(\.id))
        if hasChanges {
            changedIDs = Set(previous.byID.keys).subtracting(ids)
            if !changedIDs.isEmpty { invalidate(baseline.inventoryRevision) }
        }
        records.reserveCapacity(walletIDs.count)
        for id in walletIDs {
            try checkCancellation()
            let data: Data
            let wallet: WalletContainer
            do {
                data = try keychain.readWalletRecord(id: id)
                guard let decoded = WalletContainer(validating: id, data: data) else { throw WalletRecordChange.corrupt }
                wallet = decoded
            } catch WalletRecordChange.missing {
                enumeratedIDs?.remove(id)
                changedIDs.insert(id)
                invalidate(baseline.inventoryRevision)
                throw WalletsManager.LoadFailure.unavailable
            } catch WalletRecordChange.corrupt {
                corruptIDs.insert(id)
                continue
            }
            let old = previous.byID[id]
            let record = WalletRecord(wallet, data, previous: old)
            records.append(record)
            if old?.isCurrent == false { hasChanges = true }
            guard let old, old.sourceDigest != record.digest else { continue }
            hasChanges = true
            if !old.wallet.hasSameAccountSource(as: record.snapshot) || old.wallet.accounts != record.snapshot.accounts {
                if changedIDs.isEmpty { invalidate(baseline.inventoryRevision) }
                changedIDs.insert(id)
            }
        }
        inventory = hasChanges || foundCorruption ? WalletInventory(records) : previous
    }
}

final class WalletStoreValidity: Sendable {
    struct WalletCheck: Equatable, Sendable {
        let wallet: WalletSnapshot
        let sourceDigest: Data
        let material: WalletRepository.MaterialIdentity
        let result: WalletSnapshotValidation.Verification
    }

    struct Verification: Equatable, Sendable {
        var credential: WalletCredentialVersion?
        let checks: [String: WalletCheck]
        let listChecks: [String: WalletListSnapshot.Check]

        init(credential: WalletCredentialVersion? = nil, checks: [String: WalletCheck] = [:]) {
            self.credential = credential
            self.checks = checks
            listChecks = checks.mapValues { .init(wallet: $0.wallet, sourceDigest: $0.sourceDigest, result: $0.result) }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.credential == rhs.credential && lhs.checks == rhs.checks
        }
    }

    enum LoadOutcome: Equatable, Sendable {
        case valid
        case unavailable
        case corrupt(WalletInventory)
    }

    enum Status: Equatable, Sendable {
        case uninitialized
        case loaded(LoadOutcome)
    }

    // A concurrent read can agree with the cache but contradict the scan about to replace it.
    fileprivate struct Confirmations: Sendable {
        var records = [String: WalletRecordChange]()
        private(set) var conflicts = Set<String>()
        var walletIDs: Set<String>?
        var ambiguousIDs = false
        var credential: WalletCredentialVersion?

        mutating func record(_ change: WalletRecordChange, walletID: String) {
            if let previous = records.updateValue(change, forKey: walletID), previous != change {
                conflicts.insert(walletID)
            }
        }

        mutating func include(_ comparison: Confirmations) {
            ambiguousIDs = ambiguousIDs || comparison.ambiguousIDs
            if let ids = comparison.walletIDs {
                if let walletIDs { conflicts.formUnion(ids.symmetricDifference(walletIDs)) }
                walletIDs = ids
            }
            for (id, change) in comparison.records { record(change, walletID: id) }
            if let version = comparison.credential { credential = version }
        }

        func acceptsCredential(of read: WalletInventoryRead) -> Bool {
            guard let credential, let checked = read.credentialVersion ?? read.verification?.credential else { return true }
            return checked == credential
        }

        func accepts(_ read: WalletInventoryRead) -> Bool {
            guard acceptsCredential(of: read) else { return false }
            guard let inventory = read.inventory else { return true }
            guard !ambiguousIDs, conflicts.isEmpty else { return false }
            if let walletIDs, walletIDs != read.enumeratedIDs { return false }
            return records.allSatisfy { id, change in
                if read.corruptIDs.contains(id) { return change == .corrupt }
                return change.matches(inventory.byID[id])
            }
        }

        func accepts(_ record: WalletRecordVersion) -> Bool {
            let id = record.wallet.id
            if let walletIDs, !walletIDs.contains(id) { return false }
            return !ambiguousIDs && !conflicts.contains(id) && records[id]?.matches(record) != false
        }
    }

    struct Snapshot: Sendable {
        fileprivate var confirmations: Confirmations?
        var inventory = WalletInventory()
        var verification = Verification()
        private var authorizationCredential: WalletCredentialVersion?
        var checks: [String: WalletCheck] { verification.checks }
        var lastSuccessfulLoadRevision: UInt64 = 0
        var lastMutationRevision: UInt64 = 0
        var obsoleteInventoryThrough: UInt64 = 0
        fileprivate var pendingMutation: WalletRepository.State?
        var inventoryRevision: UInt64 { max(lastSuccessfulLoadRevision, lastMutationRevision) }
        var lastFailureRevision: UInt64 = 0
        var revision: UInt64 { max(inventoryRevision, lastFailureRevision) }
        var lastCorruptionRevision: UInt64?
        var epoch: UInt64 = 0
        private(set) var lastCredentialChangeEpoch: UInt64 = 0
        var externalChangeRevision: UInt64 = 0
        var status = Status.uninitialized

        func canApplyComparison(_ read: WalletInventoryRead) -> Bool {
            inventoryRevision == read.baseline.inventoryRevision &&
                lastCorruptionRevision == read.baseline.lastCorruptionRevision &&
                externalChangeRevision == read.observed
        }

        func canApplyCredential(from read: WalletInventoryRead) -> Bool {
            verification.credential == read.baseline.verification.credential &&
                authorizationCredential == read.baseline.authorizationCredential
        }

        mutating func invalidateCredential() {
            epoch &+= 1
            lastCredentialChangeEpoch = epoch
            authorizationCredential = nil
        }

        mutating func bindCredential(_ credential: WalletCredentialVersion) {
            if let previous = authorizationCredential, previous != credential { invalidateCredential() }
            authorizationCredential = credential
        }

        mutating func observeCredential(_ credential: WalletCredentialVersion?) {
            guard let credential else { return }
            bindCredential(credential)
            guard verification.credential != credential else { return }
            verification = Verification(credential: credential)
        }

        mutating func install(_ next: Verification) {
            if let credential = next.credential { bindCredential(credential) }
            var updated = next
            updated.credential = next.credential ?? verification.credential
            verification = updated
        }

        mutating func transition(to status: Status) {
            if self.status != status { epoch &+= 1 }
            self.status = status
        }

        mutating func installRecovery(_ records: [WalletRecordVersion]) {
            let previous = recovery?.byID ?? [:]
            let versions = records.map { record in
                if let existing = previous[record.wallet.id], existing == record { return existing }
                return WalletRecordVersion(wallet: record.wallet, sourceDigest: record.sourceDigest)
            }
            transition(to: .loaded(.corrupt(WalletInventory(recovery: versions))))
        }

        mutating func invalidateInventory() {
            obsoleteInventoryThrough = inventoryRevision
        }

        mutating func confirmRecord(_ change: WalletRecordChange, walletID: String) -> Bool {
            confirmations?.record(change, walletID: walletID)
            guard let previous = inventory.byID[walletID], !change.matches(previous) else { return false }
            previous.retire()
            invalidateInventory()
            return true
        }

        fileprivate func retireContradictedVersions(in baseline: WalletInventory, observed: Confirmations) -> Bool {
            var changed = false
            for (id, previous) in baseline.byID where !observed.accepts(previous) {
                previous.retire()
                if inventory.byID[id] === previous { changed = true }
            }
            return changed
        }

        @discardableResult
        mutating func retainRecovery(where matches: (WalletRecordVersion) -> Bool) -> Bool {
            guard let recovery, !recovery.wallets.isEmpty else { return false }
            let retained = recovery.wallets.compactMap { wallet -> WalletRecordVersion? in
                guard let record = recovery.byID[wallet.id], matches(record) else { return nil }
                return record
            }
            guard retained.count != recovery.wallets.count else { return false }
            transition(to: .loaded(.corrupt(WalletInventory(recovery: retained))))
            return true
        }

        var isValid: Bool { status == .loaded(.valid) }
        var hasUnresolvedCorruption: Bool {
            guard let lastCorruptionRevision else { return false }
            return lastCorruptionRevision > lastSuccessfulLoadRevision
        }
        var unavailableWalletIDs: Set<String> {
            Set(checks.compactMap { $0.value.result == .verified ? nil : $0.key })
        }
        var recovery: WalletInventory? {
            guard case .loaded(.corrupt(let inventory)) = status else { return nil }
            return inventory
        }
        var hasRecoveryWallets: Bool { recovery?.wallets.isEmpty == false }

        func recoveryRecord(for walletID: String) -> WalletRecordVersion? {
            recovery?.byID[walletID]
        }

        func exportRecord(for walletID: String) -> WalletRecordVersion? {
            isValid ? inventory.byID[walletID] : recoveryRecord(for: walletID)
        }
    }

    struct Token: Sendable {
        let epoch: UInt64
        let store: WalletStoreValidity
        var isCurrent: Bool { store.state.withLock { $0.epoch == epoch } }
        var credentialIsCurrent: Bool { store.state.withLock { $0.lastCredentialChangeEpoch <= epoch } }
    }

    struct ExportToken: Equatable, Sendable {
        let store: WalletStoreValidity
        let epoch: UInt64
        let record: WalletRecordVersion
        let isRecovery: Bool

        private func matches(_ current: Snapshot) -> Bool {
            guard current.epoch == epoch else { return false }
            if isRecovery { return current.recoveryRecord(for: record.wallet.id) === record }
            return record.isCurrent && current.inventory.byID[record.wallet.id] === record
        }

        var isCurrent: Bool { store.state.withLock { matches($0) } }

        func binding(credential digest: Data) throws -> Self {
            let token = try store.state.withLock { current in
                guard matches(current) else { throw WalletsManager.Error.keychainAccessFailure }
                current.bindCredential(.present(digest))
                return Self(store: store, epoch: current.epoch, record: record, isRecovery: isRecovery)
            }
            if token.epoch != epoch { store.notifyCredentialChange() }
            return token
        }

        func credentialDidChange() {
            let changed = store.state.withLock { current in
                guard matches(current) else { return false }
                current.invalidateCredential()
                return true
            }
            if changed { store.notifyCredentialChange() }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.store === rhs.store && lhs.epoch == rhs.epoch && lhs.isRecovery == rhs.isRecovery && lhs.record === rhs.record
        }

        func validate() throws {
            guard isCurrent else { throw WalletsManager.Error.keychainAccessFailure }
        }
    }

    @MainActor weak var manager: WalletsManager?
    private let state = Mutex(Snapshot())
    var snapshot: Snapshot { state.withLock { $0 } }

    func beginInventoryRead() -> Snapshot {
        state.withLock { current in
            let baseline = current
            current.confirmations = Confirmations()
            return baseline
        }
    }

    func endInventoryRead() {
        state.withLock { $0.confirmations = nil }
    }

    enum Publication {
        case loaded(WalletRepository.State)
        case observed(Bool)
        case retry
    }

    func accept(_ read: WalletInventoryRead, native: Bool) -> Publication {
        state.withLock { current in
            guard read.baseline.revision == current.revision, read.observed == current.externalChangeRevision,
                  read.inventory?.hasCurrentVersions != false,
                  current.confirmations?.accepts(read) != false else { return .retry }
            current.confirmations = nil
            let previous = current.verification
            let previousEpoch = current.epoch
            if let verification = read.verification { current.install(verification) }
            guard let inventory = read.inventory else {
                return .observed(previous != current.verification || previousEpoch != current.epoch)
            }
            current.inventory = inventory
            let changed = read.hasObservation || current.obsoleteInventoryThrough >= current.inventoryRevision
            guard native || (current.isValid && changed) else {
                current.retainRecovery { inventory.byID[$0.wallet.id] == $0 }
                return .observed(previous != current.verification || previousEpoch != current.epoch)
            }
            current.lastSuccessfulLoadRevision = current.revision &+ 1
            current.transition(to: .loaded(.valid))
            return .loaded(.init(revision: current.inventoryRevision, externalChangeRevision: read.observed, inventory: inventory))
        }
    }

    func fail(_ read: WalletInventoryRead, allowRecovery: Bool = true) {
        state.withLock { current in
            current.lastFailureRevision = current.revision &+ 1
            let confirmations = current.confirmations
            let currentRead = read.observed == current.externalChangeRevision && confirmations?.acceptsCredential(of: read) != false
            if currentRead {
                if let verification = read.verification { current.install(verification) }
                else if read.credentialChanged { current.observeCredential(read.credentialVersion) }
            }
            if read.foundCorruption {
                let recovery = allowRecovery && currentRead && read.inventory != nil
                    ? read.records.map(\.version).filter { confirmations?.accepts($0) != false } : []
                current.lastCorruptionRevision = current.lastFailureRevision
                current.installRecovery(recovery)
            } else {
                current.transition(to: .loaded(.unavailable))
            }
        }
    }

    func recoveryNeedsRetry(_ read: WalletInventoryRead) -> Bool {
        guard read.foundCorruption, read.inventory != nil else { return false }
        return state.withLock { $0.confirmations?.accepts(read) == false }
    }

    func noteExternalChange() {
        state.withLock {
            $0.externalChangeRevision &+= 1
            $0.retainRecovery { _ in false }
        }
    }

    func invalidateCachedInventory(_ revision: UInt64) {
        state.withLock {
            if $0.inventoryRevision == revision { $0.invalidateInventory() }
        }
    }

    enum Refresh { case automatic, caller }

    struct RecordRead {
        let store: WalletStoreValidity
        let walletID: String
        let previous: WalletRecordVersion?
        let recovery: WalletRecordVersion?
        let lastFailureWhenReady: UInt64?

        func confirm(_ change: WalletRecordChange, refresh: Refresh) {
            let notify = store.state.withLock { current in
                guard !current.isValid || current.lastFailureRevision == lastFailureWhenReady else { return false }
                guard current.recoveryRecord(for: walletID) === recovery else { return false }
                let retired = current.inventory.byID[walletID] === previous && current.confirmRecord(change, walletID: walletID)
                guard refresh == .automatic else { return false }
                let pruned = recovery != nil && current.retainRecovery { $0 !== recovery || change.matches($0) }
                return pruned || (retired && current.confirmations == nil)
            }
            if notify { store.notifyManager() }
        }
    }

    func beginRecordRead(_ walletID: String) -> RecordRead {
        state.withLock {
            RecordRead(store: self, walletID: walletID, previous: $0.inventory.byID[walletID],
                       recovery: $0.recoveryRecord(for: walletID),
                       lastFailureWhenReady: $0.isValid ? $0.lastFailureRevision : nil)
        }
    }

    func observePreflight(_ read: WalletInventoryRead) {
        guard read.hasChanges || read.hasInventoryChanges else { return }
        let observed = read.recordObservations
        state.withLock { current in
            if current.retireContradictedVersions(in: read.baseline.inventory, observed: observed) {
                current.invalidateInventory()
            }
        }
    }

    func observeComparison(_ read: WalletInventoryRead) {
        var observed = read.recordObservations
        let changed = state.withLock { current in
            var changed = false
            if current.canApplyComparison(read) {
                if current.canApplyCredential(from: read) {
                    observed.credential = read.credentialVersion
                    let epoch = current.epoch
                    current.observeCredential(observed.credential)
                    changed = read.credentialChanged || current.epoch != epoch
                }
                current.confirmations?.include(observed)
                let pruned = current.retainRecovery(where: observed.accepts)
                changed = changed || pruned || read.hasInventoryChanges
            }
            let retired = current.retireContradictedVersions(in: read.baseline.inventory, observed: observed)
            guard changed || retired else { return false }
            current.invalidateInventory()
            return true
        }
        if changed { notifyManager() }
    }

    private func notifyManager() {
        Task { @MainActor [weak self] in await self?.manager?.inventoryDidChange() }
    }

    private func notifyCredentialChange() {
        Task { @MainActor [weak self] in self?.manager?.exportCredentialDidChange() }
    }

    func recordVerification(_ verification: Verification, observed: UInt64) {
        state.withLock {
            if $0.externalChangeRevision == observed { $0.install(verification) }
        }
    }

    func recordMutation(_ inventory: WalletInventory, observed: UInt64) {
        state.withLock {
            $0.verification = Verification(credential: $0.verification.credential)
            $0.inventory = inventory
            $0.lastMutationRevision = $0.revision &+ 1
            if !inventory.hasCurrentVersions { $0.invalidateInventory() }
            $0.pendingMutation = .init(revision: $0.inventoryRevision, externalChangeRevision: observed, inventory: inventory)
        }
    }

    func takePendingMutation() -> WalletRepository.State? {
        state.withLock { state in
            defer { state.pendingMutation = nil }
            return state.pendingMutation
        }
    }

    func token(creatingWith credential: Data? = nil) throws -> Token {
        let (token, changed) = try state.withLock { state in
            guard state.isValid else { throw WalletsManager.Error.keychainAccessFailure }
            let epoch = state.epoch
            if let credential {
                if case .present(let previous) = state.verification.credential,
                   previous != credential, !state.inventory.byID.isEmpty {
                    throw WalletRecordChange.credential
                }
                state.bindCredential(.present(credential))
            }
            return (Token(epoch: state.epoch, store: self), state.epoch != epoch)
        }
        if changed { notifyCredentialChange() }
        return token
    }

    func token(forExporting wallet: WalletSnapshot) throws -> ExportToken {
        try state.withLock { state in
            guard wallet.encryptedMaterialDigest != nil else { throw WalletsManager.Error.keychainAccessFailure }
            if state.isValid, let record = state.inventory.byID[wallet.id] {
                return ExportToken(store: self, epoch: state.epoch, record: record, isRecovery: false)
            }
            guard let source = state.recoveryRecord(for: wallet.id), source.wallet.matchesDisplayedWallet(wallet) else {
                throw WalletsManager.Error.keychainAccessFailure
            }
            return ExportToken(store: self, epoch: state.epoch, record: source, isRecovery: true)
        }
    }

    func validate(_ token: Token) throws {
        guard token.store === self, token.isCurrent else {
            throw WalletsManager.Error.keychainAccessFailure
        }
    }
}

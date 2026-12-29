import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Darwin
import Foundation

final class ExtensionRequestFileStore: WalletSourceMutating {
    enum WalletAuthorityRemovalError: Error {
        case unavailable
    }

    struct Dependencies: Sendable {
        static func continuousTimeSinceBoot() -> TimeInterval {
            TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
        }

        let messages: AuthorityMessages
        let clock: @Sendable () -> Date
        let monotonicClock: @Sendable () -> ContinuousClock.Instant
        let systemUptime: @Sendable () -> TimeInterval
        let continuousTime: @Sendable () -> TimeInterval
        let token: @Sendable () -> UUID
        let revocationEpoch: @Sendable () -> UUID
        let crossProcessLock: CrossProcessFileLock?
        let crossProcessLockTimeoutNanoseconds: UInt64
        let crossProcessLockPollNanoseconds: UInt64
        let fileIO: ExtensionRequestStoreFiles.IO?
        let accountAvailability: WalletAccountAvailability.Acquire
        let catalogOwnedChainIds: Set<Int>
        let customNetworkArchiveWasCleared: @Sendable () throws -> Bool
        let customNetworksDidReset: @Sendable () -> Void
        let networkAvailability: WalletAccountAvailability.AcquireNetwork
        let ethereumNetworkResolver: @Sendable (Int) -> ApprovalNetworkResolution
        let completeChainAddition: ExtensionRequestExecution.CompleteChainAddition
        let resolveImmediate: ExtensionRequestExecution.ResolveImmediate

        init(
            messages: AuthorityMessages,
            clock: @escaping @Sendable () -> Date = { Date() },
            monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            systemUptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            continuousTime: @escaping @Sendable () -> TimeInterval = Dependencies.continuousTimeSinceBoot,
            token: @escaping @Sendable () -> UUID = { UUID() },
            revocationEpoch: @escaping @Sendable () -> UUID = { UUID() },
            crossProcessLock: CrossProcessFileLock? = nil,
            crossProcessLockTimeoutNanoseconds: UInt64 = 1_000_000_000,
            crossProcessLockPollNanoseconds: UInt64 = 10_000_000,
            fileIO: ExtensionRequestStoreFiles.IO? = nil,
            accountAvailability: @escaping WalletAccountAvailability.Acquire = { _ in nil },
            catalogOwnedChainIds: Set<Int> = BundledNetworkOwnership.chainIds,
            customNetworkArchiveWasCleared: @escaping @Sendable () throws -> Bool = { throw CustomNetworkRecoveryError.unavailable },
            customNetworksDidReset: @escaping @Sendable () -> Void = {},
            networkAvailability: @escaping WalletAccountAvailability.AcquireNetwork = { _ in nil },
            ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution = { _ in .unavailable },
            completeChainAddition: @escaping ExtensionRequestExecution.CompleteChainAddition = { _ in .failed(.init(messageKey: .somethingWentWrong)) },
            resolveImmediate: @escaping ExtensionRequestExecution.ResolveImmediate = { $0.response(for: $1) }
        ) {
            self.messages = messages
            self.clock = clock
            self.monotonicClock = monotonicClock
            self.systemUptime = systemUptime
            self.continuousTime = continuousTime
            self.token = token
            self.revocationEpoch = revocationEpoch
            self.crossProcessLock = crossProcessLock
            self.crossProcessLockTimeoutNanoseconds = crossProcessLockTimeoutNanoseconds
            self.crossProcessLockPollNanoseconds = crossProcessLockPollNanoseconds
            self.fileIO = fileIO
            self.accountAvailability = accountAvailability
            self.catalogOwnedChainIds = catalogOwnedChainIds
            self.customNetworkArchiveWasCleared = customNetworkArchiveWasCleared
            self.customNetworksDidReset = customNetworksDidReset
            self.networkAvailability = networkAvailability
            self.ethereumNetworkResolver = ethereumNetworkResolver
            self.completeChainAddition = completeChainAddition
            self.resolveImmediate = resolveImmediate
        }
    }

    enum ProfileRead {
        case state(ExtensionRequestProfile)
        case missing
        case corrupt
        case unavailable

        func accessing(_ handle: RequestHandle) -> Self {
            if case .state(let profile) = self, profile.deferredEthereumRequests.contains(handle) { return .unavailable }
            return self
        }
    }

    private enum RevocationLedgerRead {
        case ledger(WalletAuthorityRevocationLedger)
        case resetRequired
        case unavailable
    }

    var admission: ExtensionRequestAdmission { .init(store: self) }
    var execution: ExtensionRequestExecution { .init(store: self) }
    var delivery: ExtensionResponseDelivery { .init(store: self) }

    let clock: @Sendable () -> Date
    let continuousTime: @Sendable () -> TimeInterval
    let token: @Sendable () -> UUID
    private let revocationEpoch: @Sendable () -> UUID
    let ethereumNetworkResolver: @Sendable (Int) -> ApprovalNetworkResolution
    let executionServices: ExtensionRequestExecution.Services
    fileprivate let catalogOwnedChainIds: Set<Int>
    private let customNetworkArchiveWasCleared: @Sendable () throws -> Bool
    private let customNetworksDidReset: @Sendable () -> Void
    fileprivate let files: ExtensionRequestStoreFiles
    fileprivate let nonceJournal: EthereumNonceJournal
    let responses: ExtensionResponseEncoder

    convenience init(
        containerURL: URL?,
        dependencies: Dependencies
    ) {
        self.init(
            rootURL: containerURL?
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("BigWalletExtensionBridge", isDirectory: true),
            directoryBoundary: containerURL,
            dependencies: dependencies
        )
    }

    init(
        rootURL: URL?,
        directoryBoundary: URL?,
        dependencies: Dependencies
    ) {
        responses = ExtensionResponseEncoder(messages: dependencies.messages)
        clock = dependencies.clock
        continuousTime = dependencies.continuousTime
        token = dependencies.token
        revocationEpoch = dependencies.revocationEpoch
        ethereumNetworkResolver = dependencies.ethereumNetworkResolver
        executionServices = .init(dependencies)
        catalogOwnedChainIds = dependencies.catalogOwnedChainIds
        customNetworkArchiveWasCleared = dependencies.customNetworkArchiveWasCleared
        customNetworksDidReset = dependencies.customNetworksDidReset
        files = ExtensionRequestStoreFiles(
            rootURL: rootURL,
            directoryBoundary: directoryBoundary,
            dependencies: dependencies
        )
        nonceJournal = EthereumNonceJournal(files: files, dependencies: dependencies)
    }

    func withLock<Value>(or fallback: Value, _ body: (borrowing LockedRequestStorage) -> Value) -> Value {
        files.withLock(or: fallback) { body(LockedRequestStorage(self)) }
    }

    func withLockIfAvailable<Value>(_ body: (borrowing LockedRequestStorage) throws -> Value) rethrows -> Value? {
        try files.withLockIfAvailable { try body(LockedRequestStorage(self)) }
    }

    func withExistingStoreLock<Value>(
        unavailable: Value,
        missing: @autoclosure () -> Value,
        busy: Value? = nil,
        withoutProfileDirectory: ((borrowing LockedRequestStorage, ExtensionRequestStoreFiles.DirectoryStatus) -> Value)? = nil,
        _ body: (borrowing LockedRequestStorage) -> Value
    ) -> Value {
        let fallback: ((ExtensionRequestStoreFiles.DirectoryStatus) -> Value)? = withoutProfileDirectory.map { handler in
            { status in handler(LockedRequestStorage(self), status) }
        }
        return files.withExistingStoreLock(
            unavailable: unavailable, missing: missing(), busy: busy, withoutProfileDirectory: fallback
        ) {
            body(LockedRequestStorage(self))
        }
    }

    func sampleTime() -> ExtensionRequestProfile.ClockSample {
        .init(continuous: continuousTime(), wall: clock())
    }

    private enum AuthorityObservation {
        case snapshot(RequestAuthoritySnapshot), missing, needsRepair, unavailable
    }

    private func configurationAuthorityLocked(_ state: ExtensionRequestProfile.State, configurationKey: String, includeNonceEpoch: Bool) -> RequestAuthoritySnapshot {
        ExtensionRequestProfile.authoritySnapshot(state, configurationKey: configurationKey,
            ethereumNonceEpoch: includeNonceEpoch ? nonceJournal.configurationEpochLocked() : nil)
    }

    private func observeAuthority(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) -> AuthorityObservation {
        withExistingStoreLock(unavailable: .unavailable, missing: .missing) { storage in
            let url = files.profileURL(profileIdentifier)
            switch files.regularFileStatusLocked(at: url) {
            case .missing: return .missing
            case .regular: break
            case .unsafe, .unavailable: return .unavailable
            }
            switch storage.observeProfile(profileIdentifier: profileIdentifier) {
            case .state(let profile):
                switch readRevocationLedgerLocked() {
                case .ledger(let ledger):
                    if profile.state.revocationCursor.epoch == ledger.epoch,
                       profile.state.revocationCursor.sequence > ledger.sequence {
                        return .unavailable
                    }
                    guard profile.state.revocationCursor == ledger.cursor else { return .needsRepair }
                case .resetRequired: return .needsRepair
                case .unavailable: return .unavailable
                }
                guard case .committed(let reset) = try? files.readCustomNetworkResetLocked(),
                      profile.state.customNetworkReset == reset else { return .needsRepair }
                return .snapshot(configurationAuthorityLocked(profile.state, configurationKey: configurationKey, includeNonceEpoch: includeNonceEpoch))
            case .missing: return .missing
            case .corrupt: return .needsRepair
            case .unavailable: return .unavailable
            }
        }
    }

    func configurationSnapshot(
        configurationKey: String,
        profileIdentifier: UUID?,
        includeNonceEpoch: Bool = true
    ) -> ExtensionBridge.AuthorityReadResult {
        guard ExtensionRequestProfile.validConfigurationKey(configurationKey) else { return .unavailable }
        switch observeAuthority(configurationKey: configurationKey, profileIdentifier: profileIdentifier, includeNonceEpoch: includeNonceEpoch) {
        case .snapshot(let snapshot): return .snapshot(snapshot)
        case .unavailable: return .unavailable
        case .missing, .needsRepair: break
        }
        return withLock(or: .unavailable) { storage in
            guard case .state(let profile) = storage.recoverProfile(profileIdentifier: profileIdentifier) else { return .unavailable }
            let url = files.profileURL(profileIdentifier)
            if case .missing = files.regularFileStatusLocked(at: url) {
                guard storage.writeProfile(profile) else { return .unavailable }
            }
            return .snapshot(configurationAuthorityLocked(profile.state, configurationKey: configurationKey, includeNonceEpoch: includeNonceEpoch))
        }
    }

    func revoke(
        configurationKey: String,
        provider: InpageProvider,
        attempt: String,
        expected: RequestAuthorityVersion,
        profileIdentifier: UUID?
    ) -> ExtensionBridge.AuthorityMutationResult {
        withLock(or: .unavailable) { storage in
            let startedAt = sampleTime()
            guard ExtensionRequestProfile.validConfigurationKey(configurationKey),
                  provider == .ethereum || provider == .solana,
                  ExtensionBridge.isValidEnqueueAttempt(attempt),
                  case .state(var profile) = storage.recoverProfile(profileIdentifier: profileIdentifier, startedAt: startedAt) else { return .unavailable }
            guard storage.persistProfileIdentityIfMissing(profile) else { return .unavailable }
            let current = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey)
            if let receipt = profile.state.mutationReceipts.first(where: { $0.attempt == attempt }) {
                guard receipt.configurationKey == profile.state.permissionKey(configurationKey),
                      receipt.provider == provider, receipt.expected == expected,
                      storage.synchronizeProfile(profileIdentifier) else { return .unavailable }
                return .revoked(current)
            }
            guard ExtensionRequestProfile.authorityMatches(expected, current: current.version, provider: provider) else {
                return .stale(current)
            }
            guard profile.revokeProvider(
                configurationKey: configurationKey, provider: provider,
                attempt: attempt, expected: expected, now: startedAt.wall, responses: responses
            ), storage.writeProfile(profile) else { return .unavailable }
            return .revoked(ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey))
        }
    }

    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        try files.withRequiredLock {
            let prepared = try preparing()
            let revocations = try prepareWalletAuthorityRemovalsLocked(prepared.authorityRemovals)
            try beforeCommit()
            if let revocations, !files.publishRevocationLedgerDataLocked(revocations) {
                throw WalletAuthorityRemovalError.unavailable
            }
            return try commit(prepared.payload)
        }
    }

    func performCustomNetworkRecovery(_ recover: (_ beforeReset: () throws -> Void) throws -> Void) throws {
        try files.withRequiredLock {
            let previous = try currentCustomNetworkResetLocked()
            let proposed = UUID()
            try recover {
                try files.writeCustomNetworkResetLocked(.pending(previous: previous, proposed: proposed))
            }
            // The archive is already durable. A pending record can finish on the next profile access.
            try? commitCustomNetworkResetLocked(proposed)
        }
    }

    private func commitCustomNetworkResetLocked(_ reset: UUID) throws {
        customNetworksDidReset()
        try files.writeCustomNetworkResetLocked(.committed(reset))
    }

    fileprivate func currentCustomNetworkResetLocked() throws -> UUID? {
        switch try files.readCustomNetworkResetLocked() {
        case .committed(let reset): return reset
        case nil:
            let reset = UUID()
            try commitCustomNetworkResetLocked(reset)
            return reset
        case .pending(let previous, let proposed):
            // Repair starts with a corrupt archive. Chain insertion holds this same lock and reconciles first.
            if try customNetworkArchiveWasCleared() {
                try commitCustomNetworkResetLocked(proposed)
                return proposed
            }
            try? files.writeCustomNetworkResetLocked(.committed(previous))
            return previous
        }
    }

    private func prepareWalletAuthorityRemovalsLocked(_ removals: [WalletAuthorityRemoval]) throws -> Data? {
        guard removals.contains(where: {
            if case .accounts(let accounts) = $0 { return !accounts.isEmpty }
            return true
        }) else { return nil }
        var ledger: WalletAuthorityRevocationLedger
        switch readRevocationLedgerLocked() {
        case .ledger(let stored) where stored.sequence < Int.max:
            ledger = stored
        case .ledger(let stored):
            ledger = try freshRevocationLedger(excluding: stored.epoch)
        case .resetRequired:
            ledger = WalletAuthorityRevocationLedger(epoch: revocationEpoch())
        case .unavailable:
            throw WalletAuthorityRemovalError.unavailable
        }
        do {
            do {
                guard try ledger.record(removals) else { return nil }
                return try ledger.encoded()
            } catch WalletAuthorityRevocationLedger.Error.capacityExceeded {
                var replacement = try freshRevocationLedger(excluding: ledger.epoch)
                guard try replacement.record(removals) else { return nil }
                return try replacement.encoded()
            }
        } catch {
            throw WalletAuthorityRemovalError.unavailable
        }
    }

    private func freshRevocationLedger(excluding epoch: UUID) throws -> WalletAuthorityRevocationLedger {
        let replacement = revocationEpoch()
        guard replacement != epoch else {
            throw WalletAuthorityRemovalError.unavailable
        }
        return WalletAuthorityRevocationLedger(epoch: replacement)
    }

    private func readRevocationLedgerLocked() -> RevocationLedgerRead {
        switch files.readRevocationLedgerDataLocked() {
        case .missing: return .resetRequired
        case .data(let data):
            do {
                guard let ledger = try WalletAuthorityRevocationLedger.decode(data) else { return .resetRequired }
                return .ledger(ledger)
            } catch {
                return .unavailable
            }
        case .unavailable: return .unavailable
        }
    }

    fileprivate func currentRevocationLedgerLocked() -> WalletAuthorityRevocationLedger? {
        switch readRevocationLedgerLocked() {
        case .ledger(let ledger): return ledger
        case .resetRequired:
            let ledger = WalletAuthorityRevocationLedger(epoch: revocationEpoch())
            guard let data = try? ledger.encoded(),
                  files.publishRevocationLedgerDataLocked(data) else { return nil }
            return ledger
        case .unavailable: return nil
        }
    }

    func withRecoveredRecord<Result>(
        _ handle: RequestHandle, missing: Result, unavailable: Result,
        _ body: (borrowing LockedRequestStorage, inout ExtensionRequestProfile, Int) -> Result
    ) -> Result {
        withLock(or: unavailable) { storage in
            guard case .state(var profile) = storage.recoverProfile(handle: handle) else { return unavailable }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else { return missing }
            return body(storage, &profile, index)
        }
    }

    func observeProfile(profileIdentifier: UUID?) -> ProfileRead {
        withExistingStoreLock(unavailable: .unavailable, missing: .missing) { storage in
            storage.observeProfile(profileIdentifier: profileIdentifier)
        }
    }

    func performMaintenance() {
        let identities: [ExtensionRequestStoreFiles.ProfileFileIdentity] = withLock(or: []) { storage in
            storage.maintainStorage()
            return files.discoverProfileIdentitiesLocked()
        }
        for identity in identities {
            let maintained = withLock(or: false) { storage in
                _ = storage.recoverProfile(profileIdentifier: identity.identifier)
                return true
            }
            if !maintained { return }
        }
    }

    func performMaintenance(profileIdentifier: UUID?) {
        withLock(or: ()) { storage in
            storage.maintainStorage()
            _ = storage.recoverProfile(profileIdentifier: profileIdentifier)
        }
    }
}

struct LockedRequestStorage: ~Copyable {
    typealias ProfileRead = ExtensionRequestFileStore.ProfileRead

    private let store: ExtensionRequestFileStore
    private var files: ExtensionRequestStoreFiles { store.files }
    private var nonceJournal: EthereumNonceJournal { store.nonceJournal }

    fileprivate init(_ store: ExtensionRequestFileStore) {
        self.store = store
    }

    func maintainStorage() {
        files.removeOrphanedTemporaryFilesLocked()
        nonceJournal.maintainLocked()
    }

    func persistProfileIdentityIfMissing(_ profile: ExtensionRequestProfile) -> Bool {
        switch files.regularFileStatusLocked(at: files.profileURL(profile.state.profileIdentifier)) {
        case .missing: return writeProfile(profile)
        case .regular: return true
        case .unsafe, .unavailable: return false
        }
    }

    func expireApproval(
        in profile: inout ExtensionRequestProfile, at index: Int, now: Date, elapsed: TimeInterval
    ) -> Bool {
        let record = profile.state.records[index]
        switch record.state {
        case .pending:
            guard let request = profile.request(for: record),
                  let response = store.responses.expirationResponseData(for: request) else { return false }
            profile.complete(at: index, response: response, date: now)
            return writeProfile(profile, retiring: [record.handle])
        case .claimed:
            if profile.state.records[index].shortenApproval(to: now, now: now, continuousTime: elapsed) {
                guard writeProfile(profile) else { return false }
            }
            return false
        case .broadcastPrepared, .completed: break
        }
        return true
    }

    private enum ProfileUpdateOperation {
        case reconcileAuthority
        case recoverRequests
    }

    func observeProfile(profileIdentifier: UUID?, recoverAuthority: Bool = false) -> ProfileRead {
        readProfile(profileIdentifier: profileIdentifier, recoverAuthority: recoverAuthority) { decoded in
            guard let decoded else { return .missing }
            return .state(decoded.profile)
        }
    }

    func profileForPoll(
        handle: RequestHandle, maintenance: ResponseMaintenance,
        matching: (ExtensionRequestProfile) -> ExtensionRequestProfile.Record?
    ) -> (read: ProfileRead, checksJournal: Bool) {
        let startedAt = store.sampleTime()
        var checksJournal = false
        let read = readProfile(profileIdentifier: handle.profileIdentifier, recoverAuthority: maintenance != .none) { decoded in
            guard let decoded, let record = matching(decoded.profile) else { return .missing }
            guard !Task.isCancelled else { return .unavailable }
            checksJournal = record.nonceIssuanceGeneration != nil
            if maintenance == .none, record.state.request != nil { return .state(decoded.profile) }
            if maintenance == .interactive { maintainStorage() }
            return updateProfile(decoded, profileIdentifier: handle.profileIdentifier,
                                 startedAt: startedAt, operation: .recoverRequests).accessing(handle)
        }
        return (read, checksJournal)
    }

    func reconcileProfileAuthority(
        handle: RequestHandle,
        interrupting: (ExtensionRequestProfile.Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        let startedAt = store.sampleTime()
        return readProfile(profileIdentifier: handle.profileIdentifier, recoverAuthority: false) { decoded in
            updateProfile(decoded, profileIdentifier: handle.profileIdentifier, startedAt: startedAt,
                          operation: .reconcileAuthority, interrupting: interrupting)
        }.accessing(handle)
    }

    func recoverProfile(handle: RequestHandle, startedAt: ExtensionRequestProfile.ClockSample? = nil) -> ProfileRead {
        recoverProfile(profileIdentifier: handle.profileIdentifier, startedAt: startedAt).accessing(handle)
    }

    func recoverProfile(
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample? = nil,
        authorize: (ExtensionRequestProfile?) -> Bool = { _ in true }
    ) -> ProfileRead {
        let start = startedAt ?? store.sampleTime()
        return readProfile(profileIdentifier: profileIdentifier, recoverAuthority: true) { decoded in
            guard authorize(decoded?.profile) else { return .missing }
            return updateProfile(decoded, profileIdentifier: profileIdentifier, startedAt: start, operation: .recoverRequests)
        }
    }

    private func readProfile(
        profileIdentifier: UUID?,
        recoverAuthority: Bool,
        consume: (ExtensionRequestProfileCodec.DecodedProfile?) -> ProfileRead
    ) -> ProfileRead {
        switch files.readProfileLocked(profileIdentifier: profileIdentifier, recoverAuthority: recoverAuthority, cache: .update) {
        case .decoded(let decoded): return consume(decoded)
        case .missing: return consume(nil)
        case .corrupt: return .corrupt
        case .unavailable: return .unavailable
        }
    }

    private func updateProfile(
        _ decoded: ExtensionRequestProfileCodec.DecodedProfile?,
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        interrupting: (ExtensionRequestProfile.Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        guard files.prepareDirectoriesLocked(), let ledger = store.currentRevocationLedgerLocked() else { return .unavailable }
        let reset: UUID?
        do { reset = try store.currentCustomNetworkResetLocked() }
        catch { return .unavailable }
        guard let decoded else {
            var profile = emptyProfile(profileIdentifier, revocationCursor: ledger.cursor)
            profile.state.customNetworkReset = reset
            return .state(profile)
        }
        return reconcileProfile(decoded, ledger: ledger, customNetworkReset: reset, startedAt: startedAt,
                                operation: operation, interrupting: interrupting)
    }

    private func reconcileProfile(
        _ decoded: ExtensionRequestProfileCodec.DecodedProfile,
        ledger: WalletAuthorityRevocationLedger,
        customNetworkReset: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        interrupting: (ExtensionRequestProfile.Record) -> Bool
    ) -> ProfileRead {
        let now = startedAt.wall
        var profile = decoded.profile
        if let resetOrigins = decoded.resetOrigins {
            for key in resetOrigins {
                profile.state.notifications.enqueue(key, at: now)
            }
        }
        var locksToRemove = [RequestHandle]()
        var releasedOwners = [RequestHandle: Bool]()
        func ownerReleased(_ handle: RequestHandle) -> Bool {
            if let released = releasedOwners[handle] { return released }
            let released = files.operationLockStatusLocked(handle: handle) == .unlocked
            releasedOwners[handle] = released
            return released
        }
        guard let restored = nonceJournal.restoreBroadcastsLocked(
            in: &profile, startedAt: startedAt, ownerReleased: ownerReleased, recordOwnerRelease: { releasedOwners[$0] = $1 },
            interrupting: interrupting, locksToRemove: &locksToRemove
        ) else { return .unavailable }
        let staleOrigins = Set(profile.state.records.compactMap { record -> String? in
            switch record.state {
            case .pending, .claimed:
                guard !profile.deferredEthereumRequests.contains(record.handle),
                      !ExtensionRequestProfile.authorityIsCurrent(record, in: profile.state) else { return nil }
                return record.configurationKey
            case .completed, .broadcastPrepared: return nil
            }
        })
        for origin in staleOrigins {
            guard profile.invalidateStaleRequests(configurationKey: origin, excluding: nil, now: now, responses: store.responses) else { return .unavailable }
        }
        guard let reconciled = profile.reconcileWalletAuthority(with: ledger, customNetworkReset: customNetworkReset,
            catalogOwnedChainIds: store.catalogOwnedChainIds, now: now, responses: store.responses) else { return .unavailable }
        let requiresReadBack = decoded.resetOrigins != nil || !staleOrigins.isEmpty || restored || reconciled
        let normalizedDates = profile.normalizeFutureDates(now: now)
        var changed = requiresReadBack || normalizedDates
        switch operation {
        case .reconcileAuthority:
            break
        case .recoverRequests:
            if nonceJournal.clearPublishedSettlementsLocked(in: &profile) { changed = true }
            let abandonedHandles = Set(profile.state.records.compactMap { record -> RequestHandle? in
                guard !profile.deferredEthereumRequests.contains(record.handle) else { return nil }
                switch record.state {
                case .claimed, .broadcastPrepared:
                    guard ownerReleased(record.handle) else { return nil }
                    nonceJournal.observeReleasedOwnerLocked(record)
                    return record.handle
                case .pending, .completed:
                    return nil
                }
            })
            guard let maintenance = profile.maintain(startedAt: startedAt, checkedAt: store.sampleTime(),
                                                    recoveredReceiptExpired: nonceJournal.recoveredReceiptExpiredLocked,
                                                    abandonedHandles: abandonedHandles, responses: store.responses) else {
                return .unavailable
            }
            changed = changed || maintenance.changed
            locksToRemove += maintenance.operationLocksToRemove
        }
        guard changed else { return .state(profile) }
        guard ExtensionRequestProfile.makeRoomForAuthority(in: &profile.state, now: now),
              writeProfile(profile, failureRecovery: requiresReadBack ? .readBack : .none, retiring: locksToRemove) else {
            return .unavailable
        }
        return .state(profile)
    }

    private func emptyProfile(
        _ profileIdentifier: UUID?,
        revocationCursor: WalletAuthorityRevocationLedger.Cursor
    ) -> ExtensionRequestProfile {
        ExtensionRequestProfile(
            state: ExtensionRequestProfile.State(
                profileIdentifier: profileIdentifier,
                authorityEpoch: store.token(),
                revocationCursor: revocationCursor
            )
        )
    }

    func writeProfile(
        _ profile: ExtensionRequestProfile,
        failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery = .readBack,
        retiring handles: [RequestHandle] = [],
        beforePublication: () -> Bool = { true }
    ) -> Bool {
        guard let data = ExtensionRequestProfileCodec.profileData(profile), beforePublication() else { return false }
        guard files.publishProfileDataLocked(
            data, profileIdentifier: profile.state.profileIdentifier, failureRecovery: failureRecovery
        ) else { return false }
        for handle in handles { removeOperationLock(handle: handle) }
        return true
    }

    func persistMutation(_ profile: ExtensionRequestProfile) -> ExtensionBridge.StoreMutationResult {
        writeProfile(profile) ? .persisted : .retryablePersistenceFailure
    }

    func synchronizeProfile(_ profileIdentifier: UUID?) -> Bool {
        files.synchronizeProfileLocked(profileIdentifier)
    }

    func synchronizedMutationResult(_ profileIdentifier: UUID?) -> ExtensionBridge.StoreMutationResult {
        synchronizeProfile(profileIdentifier) ? .persisted : .retryablePersistenceFailure
    }

    func acquireOperationLease(for record: ExtensionRequestProfile.Record) -> ExtensionBridge.OperationLease? {
        guard let lease = files.acquireOperationLeaseLocked(for: record.handle) else { return nil }
        if record.nonceIssuanceGeneration != nil {
            guard let held = lease.heldFileMetadata else { return nil }
            do { try nonceJournal.clearPreviousReservationLocked(record.handle, held: held) }
            catch { return nil }
        }
        return lease
    }

    @discardableResult
    func removeOperationLock(handle: RequestHandle) -> Bool {
        files.removeOperationLockLocked(handle: handle)
    }

    func interruptNativeRecord(
        in profile: inout ExtensionRequestProfile, at index: Int
    ) -> ExtensionBridge.NativeInterruptionResult {
        let record = profile.state.records[index]
        if case .broadcastPrepared = record.state, files.operationLockStatusLocked(handle: record.handle) == .unlocked {
            nonceJournal.observeReleasedOwnerLocked(record)
        }
        guard profile.interruptNativeRecord(at: index, now: store.clock(), responses: store.responses),
              writeProfile(profile) else { return .retryablePersistenceFailure }
        defer { removeOperationLock(handle: record.handle) }
        guard case .broadcastPrepared(let claimID, let request, let stored, _) = record.state else { return .interrupted }
        if request.provider == .ethereum,
           let json = ExtensionRequestProfileCodec.responseJSON(stored, id: record.id),
           let hash = ExtensionRequestProfileCodec.checkpointHash(in: json),
           store.responses.ethereumJournalResponse(.uncertain(hash), id: record.id) == stored {
            nonceJournal.recordPublishedUnknownLocked(hash: hash, data: stored, record: record, claimID: claimID)
        }
        return .responseReady
    }

    func nonceAdmission(
        for ingress: ExtensionBridge.Ingress, profileIdentifier: UUID?, ownerDigest: Data, at now: Date
    ) -> EthereumNonceJournal.Admission {
        nonceJournal.admissionLocked(at: now, attempt: ingress.request.enqueueAttempt, profileIdentifier: profileIdentifier,
                                     fingerprint: ingress.fingerprint, ownerDigest: ownerDigest)
    }

    func reserveNonce(
        key: EthereumNonceJournal.Key, automatic: Bool, record: ExtensionRequestProfile.Record,
        admissionDeadline: Date, claimID: UUID, held: FileDescriptorMetadata
    ) throws -> Bool {
        try nonceJournal.reserveLocked(key: key, automatic: automatic, record: record,
                                       admissionDeadline: admissionDeadline, claimID: claimID, held: held)
    }

    func checkpoint(
        transactionHash: String, handle: RequestHandle, claimID: UUID, lease: inout ExtensionBridge.BroadcastDispatchPermit.Lease
    ) throws {
        guard let lock = try files.nonceBroadcastLock(exclusive: false) else { throw CocoaError(.fileLocking) }
        lease = .init(nonceLock: lock)
        try nonceJournal.checkpointLocked(transactionHash: transactionHash, handle: handle, claimID: claimID)
    }

    func persistNotSubmitted(transactionHash: String, record: ExtensionRequestProfile.Record) -> Data? {
        nonceJournal.persistNotSubmittedLocked(transactionHash: transactionHash, record: record)
    }

    func settle(_ settlement: EthereumNonceJournal.Settlement, for binding: ExtensionBridge.RequestBinding) -> Bool {
        nonceJournal.settleLocked(settlement, handle: binding.handle, fingerprint: binding.fingerprint)
    }

    func settleVerifiedBroadcast(
        _ settlement: EthereumNonceJournal.Settlement, for binding: ExtensionBridge.RequestBinding
    ) throws -> Bool {
        try nonceJournal.settleVerifiedBroadcastLocked(settlement, handle: binding.handle, fingerprint: binding.fingerprint)
    }

    func savePendingSettlement(
        _ settlement: EthereumNonceJournal.Settlement, in profile: inout ExtensionRequestProfile, at index: Int
    ) -> Bool {
        guard let uptime = try? nonceJournal.currentUptime() else { return false }
        profile.state.records[index].pendingEthereumSettlement = .init(settlement: settlement, protectedAtUptime: uptime)
        return writeProfile(profile)
    }

    func recoveredReceiptExpired(
        _ retention: inout EthereumNonceJournal.ReceiptRetention, record: ExtensionRequestProfile.Record, now: Date
    ) throws -> Bool {
        try nonceJournal.recoveredReceiptExpiredLocked(&retention, record: record, now: now)
    }

    func ethereumResponse(
        handle: RequestHandle, ownerDigest: Data, matching record: ExtensionRequestProfile.Record?
    ) throws -> EthereumNonceJournal.Recovery {
        try nonceJournal.responseLocked(handle: handle, ownerDigest: ownerDigest, matching: record)
    }
}

extension ExtensionBridge.BroadcastDispatchPermit {
    struct Lease: Sendable {
        private let nonceLock: FileHandle?

        init() { nonceLock = nil }

        fileprivate init(nonceLock: FileHandle) {
            self.nonceLock = nonceLock
        }
    }
}

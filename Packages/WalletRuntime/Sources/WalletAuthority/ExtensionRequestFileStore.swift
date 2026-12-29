import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Darwin
import Foundation
import Synchronization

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
    private let catalogOwnedChainIds: Set<Int>
    private let customNetworkArchiveWasCleared: @Sendable () throws -> Bool
    private let customNetworksDidReset: @Sendable () -> Void
    let files: ExtensionRequestStoreFiles
    let nonceJournal: EthereumNonceJournal
    let responses: ExtensionResponseEncoder
    private let codec: Mutex<ExtensionRequestProfileCodec>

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
        codec = Mutex(ExtensionRequestProfileCodec())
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

    private enum AuthorityObservation {
        case snapshot(RequestAuthoritySnapshot), missing, needsRepair, unavailable
    }

    private func configurationAuthorityLocked(_ state: ExtensionRequestProfile.State, configurationKey: String, includeNonceEpoch: Bool) -> RequestAuthoritySnapshot {
        ExtensionRequestProfile.authoritySnapshot(state, configurationKey: configurationKey,
            ethereumNonceEpoch: includeNonceEpoch ? nonceJournal.configurationEpochLocked() : nil)
    }

    private func observeAuthority(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) -> AuthorityObservation {
        files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            let url = files.profileURL(profileIdentifier)
            switch files.regularFileStatusLocked(at: url) {
            case .missing: return .missing
            case .regular: break
            case .unsafe, .unavailable: return .unavailable
            }
            switch observeProfileLocked(profileIdentifier: profileIdentifier) {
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
        return files.withLock(or: .unavailable) {
            guard case .state(let profile) = recoverProfileLocked(profileIdentifier: profileIdentifier) else { return .unavailable }
            let url = files.profileURL(profileIdentifier)
            if case .missing = files.regularFileStatusLocked(at: url) {
                guard writeProfileLocked(profile, failureRecovery: .readBack) else { return .unavailable }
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
        files.withLock(or: .unavailable) {
            let startedAt = sampleTime()
            guard ExtensionRequestProfile.validConfigurationKey(configurationKey),
                  provider == .ethereum || provider == .solana,
                  ExtensionBridge.isValidEnqueueAttempt(attempt),
                  case .state(var profile) = recoverProfileLocked(profileIdentifier: profileIdentifier, startedAt: startedAt) else { return .unavailable }
            guard persistProfileIdentityIfMissing(profile) else { return .unavailable }
            let current = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey)
            if let receipt = profile.state.mutationReceipts.first(where: { $0.attempt == attempt }) {
                guard receipt.configurationKey == profile.state.permissionKey(configurationKey),
                      receipt.provider == provider, receipt.expected == expected,
                      files.synchronizeProfileLocked(profileIdentifier) else { return .unavailable }
                return .revoked(current)
            }
            guard ExtensionRequestProfile.authorityMatches(expected, current: current.version, provider: provider) else {
                return .stale(current)
            }
            guard profile.revokeProvider(
                configurationKey: configurationKey, provider: provider,
                attempt: attempt, expected: expected, now: startedAt.wall, responses: responses
            ), writeProfileLocked(profile, failureRecovery: .readBack) else { return .unavailable }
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

    private func currentCustomNetworkResetLocked() throws -> UUID? {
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

    private func currentRevocationLedgerLocked() -> WalletAuthorityRevocationLedger? {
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

    func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool = false) -> ExtensionBridge.RecoveryRequestsResult {
        files.withLock(or: .unavailable) {
            if maintaining {
                files.removeOrphanedTemporaryFilesLocked()
                nonceJournal.maintainLocked()
            }
            guard case .state(let profile) = recoverProfileLocked(profileIdentifier: profileIdentifier) else { return .unavailable }
            var recovery = profile.state.records.filter { $0.state.isActive && !profile.deferredEthereumRequests.contains($0.handle) }
            let completed = profile.state.records.lazy.filter(profile.shouldListCompletion)
            guard completed.isEmpty || files.synchronizeProfileLocked(profileIdentifier) else { return .unavailable }
            let limit = ExtensionBridge.maximumRetainedRequests
            let manualLimit = min(ExtensionBridge.maximumRequests, limit - recovery.count)
            let manual = completed.filter { $0.purpose == .manualSwitch }.prefix(manualLimit)
            recovery.append(contentsOf: manual)
            var notifiedOrigins = Set<String>()
            for record in completed.reversed() {
                guard recovery.count < limit else { break }
                if record.purpose != .manualSwitch, notifiedOrigins.insert(record.configurationKey).inserted {
                    recovery.append(record)
                }
            }
            let requests = recovery.map { record in
                RecoveryRequest(handle: record.handle, configurationKey: record.configurationKey,
                    manual: record.purpose == .manualSwitch, phase: record.phase,
                    nativeDeliveryReceipt: record.phase == .approving ? record.nativeDeliveryReceipt : nil)
            }
            let hasNotifications = !profile.state.notifications.isEmpty
            return profile.deferredEthereumRequests.isEmpty
                ? .available(requests, hasNotifications: hasNotifications)
                : .partial(requests, hasNotifications: hasNotifications)
        }
    }

    func takeConfigurationNotifications(
        profileIdentifier: UUID?, includeRetries: Bool, cycleToken: String
    ) -> [ConfigurationNotification]? {
        guard WireProtocol.validate(.privateToken, value: cycleToken) else { return nil }
        return files.withExistingStoreLock(unavailable: nil, missing: []) {
            var profile: ExtensionRequestProfile
            switch observeProfileLocked(profileIdentifier: profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return []
            case .corrupt, .unavailable: return nil
            }
            guard !profile.state.notifications.isEmpty else { return [] }
            _ = profile.state.notifications.expire(at: clock())
            let batch = profile.state.notifications.take(includeRetries: includeRetries, cycleToken: cycleToken)
            guard !batch.isEmpty else { return [] }
            guard writeProfileLocked(profile, failureRecovery: .readBack) else { return nil }
            return batch
        }
    }

    func acknowledgeConfigurationNotifications(
        _ tokens: [UUID], profileIdentifier: UUID?
    ) -> ExtensionBridge.StoreMutationResult {
        guard !tokens.isEmpty, tokens.count <= ExtensionBridge.maximumRetainedRequests else { return .ownershipLost }
        let acknowledged = Set(tokens)
        guard acknowledged.count == tokens.count else { return .ownershipLost }
        return files.withExistingStoreLock(unavailable: .retryablePersistenceFailure, missing: .persisted) {
            var profile: ExtensionRequestProfile
            switch observeProfileLocked(profileIdentifier: profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return .persisted
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            guard profile.state.notifications.acknowledge(acknowledged) else {
                return synchronizedMutationResultLocked(profileIdentifier)
            }
            return writeProfileLocked(profile, failureRecovery: .readBack) ? .persisted : .retryablePersistenceFailure
        }
    }

    func authorityIsCurrent(handle: RequestHandle) -> Bool {
        files.withLock(or: false) {
            guard case .state(let profile) = recoverProfileLocked(handle: handle),
                  let record = profile.state.records.first(where: { $0.handle == handle }),
               record.state.isActive else { return false }
            return ExtensionRequestProfile.authorityIsCurrent(record, in: profile.state)
        }
    }

    func persistProfileIdentityIfMissing(_ profile: ExtensionRequestProfile) -> Bool {
        switch files.regularFileStatusLocked(at: files.profileURL(profile.state.profileIdentifier)) {
        case .missing: return writeProfileLocked(profile, failureRecovery: .readBack)
        case .regular: return true
        case .unsafe, .unavailable: return false
        }
    }

    func list(profileIdentifier: UUID?) -> ExtensionBridge.QueueResult {
        return files.withLock(or: .unavailable) {
            guard case .state(let profile) = recoverProfileLocked(profileIdentifier: profileIdentifier) else { return .unavailable }
            let completedCount = max(
                0,
                ExtensionBridge.maximumRetainedRequests -
                    profile.state.records.filter { $0.state.isActive && !profile.deferredEthereumRequests.contains($0.handle) }.count
            )
            let completedHandles = Set(profile.state.records.lazy.filter(profile.shouldListCompletion)
                .prefix(completedCount).map(\.handle))
            var snapshots = [RequestHandle: ExtensionBridge.QueueEntry]()
            for (sequence, record) in profile.state.records.enumerated() {
                guard !profile.deferredEthereumRequests.contains(record.handle),
                      record.state.isActive || completedHandles.contains(record.handle) else { continue }
                snapshots[record.handle] = .init(handle: record.handle, configurationKey: record.configurationKey,
                                                 createdAt: record.createdAt, sequence: sequence, phase: record.phase)
            }
            if profile.deferredEthereumRequests.isEmpty { return .available(snapshots) }
            if snapshots.isEmpty { return .unavailable }
            return .partial(snapshots, deferred: profile.deferredEthereumRequests)
        }
    }

    func withRecoveredRecord<Result>(
        _ handle: RequestHandle, missing: Result, unavailable: Result,
        _ body: (inout ExtensionRequestProfile, Int) -> Result
    ) -> Result {
        files.withLock(or: unavailable) {
            guard case .state(var profile) = recoverProfileLocked(handle: handle) else { return unavailable }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else { return missing }
            return body(&profile, index)
        }
    }

    func observeDelivery(handle: RequestHandle) -> ExtensionBridge.DeliveryObservationResult {
        withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { profile, index in
            let record = profile.state.records[index]
            return .found(.init(
                handle: record.handle, configurationKey: record.configurationKey,
                phase: record.phase, isManualSwitch: record.purpose == .manualSwitch,
                nativeDeliveryNonce: record.nativeDeliveryNonce, nativeDeliveryReceipt: record.nativeDeliveryReceipt
            ))
        }
    }

    func expireApprovalLocked(
        in profile: inout ExtensionRequestProfile, at index: Int, now: Date, elapsed: TimeInterval
    ) -> Bool {
        let record = profile.state.records[index]
        switch record.state {
        case .pending:
            guard let request = profile.request(for: record),
                  let response = responses.expirationResponseData(for: request) else { return false }
            profile.complete(at: index, response: response, date: now)
            guard writeProfileLocked(profile, failureRecovery: .readBack) else { return false }
            files.removeOperationLockLocked(handle: record.handle)
        case .claimed:
            if profile.state.records[index].shortenApproval(to: now, now: now, continuousTime: elapsed) {
                guard writeProfileLocked(profile, failureRecovery: .readBack) else { return false }
            }
            return false
        case .broadcastPrepared, .completed: break
        }
        return true
    }

    func sampleTime() -> ExtensionRequestProfile.ClockSample {
        .init(continuous: continuousTime(), wall: clock())
    }

    private enum ProfileUpdateOperation: Equatable {
        case reconcileAuthority
        case recoverRequests
    }

    func observeProfile(profileIdentifier: UUID?) -> ProfileRead {
        files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            observeProfileLocked(profileIdentifier: profileIdentifier)
        }
    }

    func observeProfileLocked(
        profileIdentifier: UUID?, recoverAuthority: Bool = false,
        consume: (ExtensionRequestProfileCodec.DecodedProfile) -> ProfileRead = { .state($0.profile) }
    ) -> ProfileRead {
        readProfileLocked(at: files.profileURL(profileIdentifier), profileIdentifier: profileIdentifier,
                          recoverAuthority: recoverAuthority) { decoded in
            guard let decoded else { return .missing }
            return consume(decoded)
        }
    }

    private func readProfileLocked(
        at url: URL,
        profileIdentifier: UUID?,
        recoverAuthority: Bool,
        consume: (ExtensionRequestProfileCodec.DecodedProfile?) -> ProfileRead
    ) -> ProfileRead {
        switch files.readProfileDataLocked(at: url) {
        case .data(let data):
            let decoded = codec.withLock { codec in
                let result = codec.decodeProfile(data, expectedIdentifier: profileIdentifier, recoverAuthority: recoverAuthority)
                codec.scheduleEvictionIfNeeded {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak self] in
                        self?.codec.withLock { $0.evict() }
                    }
                }
                return result
            }
            guard let decoded else { return .corrupt }
            return consume(decoded)
        case .missing:
            codec.withLock { $0.invalidate() }
            return consume(nil)
        case .corrupt:
            codec.withLock { $0.invalidate() }
            return .corrupt
        case .unavailable:
            codec.withLock { $0.invalidate() }
            return .unavailable
        }
    }

    func reconcileProfileAuthorityLocked(
        handle: RequestHandle,
        interrupting: (ExtensionRequestProfile.Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        return updateProfileFileLocked(
            at: files.profileURL(handle.profileIdentifier),
            profileIdentifier: handle.profileIdentifier,
            startedAt: sampleTime(),
            operation: .reconcileAuthority,
            interrupting: interrupting
        ).accessing(handle)
    }

    func recoverProfileLocked(handle: RequestHandle, startedAt: ExtensionRequestProfile.ClockSample? = nil) -> ProfileRead {
        recoverProfileLocked(profileIdentifier: handle.profileIdentifier, startedAt: startedAt).accessing(handle)
    }

    func recoverProfileLocked(
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample? = nil,
        authorize: (ExtensionRequestProfile?) -> Bool = { _ in true }
    ) -> ProfileRead {
        let start = startedAt ?? sampleTime()
        return updateProfileFileLocked(
            at: files.profileURL(profileIdentifier), profileIdentifier: profileIdentifier,
            startedAt: start, operation: .recoverRequests, authorize: authorize
        )
    }

    private func updateProfileFileLocked(
        at url: URL,
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        authorize: (ExtensionRequestProfile?) -> Bool = { _ in true },
        interrupting: (ExtensionRequestProfile.Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        readProfileLocked(at: url, profileIdentifier: profileIdentifier, recoverAuthority: operation == .recoverRequests) { decoded in
            guard authorize(decoded?.profile) else { return .missing }
            return updateDecodedProfileLocked(decoded, profileIdentifier: profileIdentifier, startedAt: startedAt,
                                              operation: operation, interrupting: interrupting)
        }
    }

    func recoverDecodedProfileLocked(
        _ decoded: ExtensionRequestProfileCodec.DecodedProfile,
        handle: RequestHandle, startedAt: ExtensionRequestProfile.ClockSample, maintaining: Bool
    ) -> ProfileRead {
        if maintaining {
            files.removeOrphanedTemporaryFilesLocked()
            nonceJournal.maintainLocked()
        }
        return updateDecodedProfileLocked(decoded, profileIdentifier: handle.profileIdentifier,
                                          startedAt: startedAt, operation: .recoverRequests).accessing(handle)
    }

    private func updateDecodedProfileLocked(
        _ decoded: ExtensionRequestProfileCodec.DecodedProfile?,
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        interrupting: (ExtensionRequestProfile.Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        guard files.prepareDirectoriesLocked(), let ledger = currentRevocationLedgerLocked() else { return .unavailable }
        let reset: UUID?
        do { reset = try currentCustomNetworkResetLocked() }
        catch { return .unavailable }
        guard let decoded else {
            var profile = emptyProfile(profileIdentifier, revocationCursor: ledger.cursor)
            profile.state.customNetworkReset = reset
            return .state(profile)
        }
        return reconcileProfileLocked(decoded, ledger: ledger, customNetworkReset: reset, startedAt: startedAt,
                                      operation: operation, interrupting: interrupting)
    }

    private func reconcileProfileLocked(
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
            guard profile.invalidateStaleRequests(configurationKey: origin, excluding: nil, now: now, responses: responses) else { return .unavailable }
        }
        guard let reconciled = profile.reconcileWalletAuthority(with: ledger, customNetworkReset: customNetworkReset,
            catalogOwnedChainIds: catalogOwnedChainIds, now: now, responses: responses) else { return .unavailable }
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
            guard let maintenance = profile.maintain(startedAt: startedAt, checkedAt: sampleTime(),
                                                    recoveredReceiptExpired: nonceJournal.recoveredReceiptExpiredLocked,
                                                    abandonedHandles: abandonedHandles, responses: responses) else {
                return .unavailable
            }
            changed = changed || maintenance.changed
            locksToRemove += maintenance.operationLocksToRemove
        }
        guard changed else { return .state(profile) }
        guard ExtensionRequestProfile.makeRoomForAuthority(in: &profile.state, now: now),
              writeProfileLocked(profile, failureRecovery: requiresReadBack ? .readBack : .none) else {
            return .unavailable
        }
        for handle in locksToRemove {
            files.removeOperationLockLocked(handle: handle)
        }
        return .state(profile)
    }

    func performMaintenance() {
        let candidates: [ExtensionRequestStoreFiles.ProfileFileCandidate] = files.withLock(or: []) {
            files.removeOrphanedTemporaryFilesLocked()
            nonceJournal.maintainLocked()
            return files.discoverProfileCandidates()
        }
        for candidate in candidates {
            let maintained = files.withLock(or: false) {
                _ = updateProfileFileLocked(
                    at: candidate.url,
                    profileIdentifier: candidate.identity.identifier,
                    startedAt: sampleTime(), operation: .recoverRequests
                )
                return true
            }
            if !maintained { return }
        }
    }

    func performMaintenance(profileIdentifier: UUID?) {
        _ = files.withLock(or: false) {
            files.removeOrphanedTemporaryFilesLocked()
            nonceJournal.maintainLocked()
            _ = updateProfileFileLocked(
                at: files.profileURL(profileIdentifier),
                profileIdentifier: profileIdentifier,
                startedAt: sampleTime(), operation: .recoverRequests
            )
            return true
        }
    }

    func writeProfileLocked(
        _ profile: ExtensionRequestProfile,
        failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery = .none
    ) -> Bool {
        guard let data = ExtensionRequestProfileCodec.profileData(profile) else { return false }
        return publishProfileLocked(
            data, profileIdentifier: profile.state.profileIdentifier,
            failureRecovery: failureRecovery
        )
    }

    func publishProfileLocked(
        _ data: Data,
        profileIdentifier: UUID?,
        failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery
    ) -> Bool {
        defer { codec.withLock { $0.invalidate() } }
        return files.publishProfileDataLocked(data, profileIdentifier: profileIdentifier, failureRecovery: failureRecovery)
    }

    func synchronizedMutationResultLocked(
        _ profileIdentifier: UUID?
    ) -> ExtensionBridge.StoreMutationResult {
        files.synchronizeProfileLocked(profileIdentifier)
            ? .persisted
            : .retryablePersistenceFailure
    }

    private func emptyProfile(
        _ profileIdentifier: UUID?,
        revocationCursor: WalletAuthorityRevocationLedger.Cursor
    ) -> ExtensionRequestProfile {
        ExtensionRequestProfile(
            state: ExtensionRequestProfile.State(
                profileIdentifier: profileIdentifier,
                authorityEpoch: token(),
                revocationCursor: revocationCursor
            )
        )
    }
}

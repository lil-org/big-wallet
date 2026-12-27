import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import CryptoKit
import Darwin
import Foundation
import Synchronization

final class ExtensionRequestFileStore: WalletSourceMutating {
    enum WalletAuthorityRemovalError: Error {
        case unavailable
    }

    enum ChainAdditionCompletion: Sendable {
        case completed
        case failed(ProviderResponseError)
        case busy
    }

    enum ApprovedCompletionAttempt: Sendable {
        case finished(ExtensionBridge.StoreMutationResult)
        case retry

        fileprivate static func storageUnavailable(for permit: ExtensionBridge.ApprovedExecutionPermit) -> Self {
            permit.claim.lifecycle.checkpointedBroadcast == nil ? .finished(.retryablePersistenceFailure) : .retry
        }
    }

    enum ImmediateResolutionError: Error {
        case unavailable
    }

    typealias CompleteChainAddition = @Sendable (ExtensionBridge.ApprovedExecutionPermit) -> ChainAdditionCompletion
    typealias ResolveImmediate = @Sendable (ImmediateResolution, SafariRequest) throws -> ResponseToExtension?

    enum ImmediateCompletionStep: Sendable {
        case completed(ExtensionBridge.StoreMutationResult)
        case needsResolution(ImmediateCompletion)
    }

    struct ImmediateCompletion: Sendable {
        fileprivate enum Ownership: Sendable {
            case pending(ExtensionRequestProfile.ReceiptIdentity?)
            case claim(ExtensionBridge.ApprovalClaim)
        }

        fileprivate let store: ExtensionRequestFileStore
        fileprivate let binding: ExtensionBridge.RequestBinding
        fileprivate let ownership: Ownership
        fileprivate let resolution: ImmediateResolution

        var requiresNetworkResolution: Bool {
            if case .ethereumChain = resolution { return true }
            return false
        }
    }

    struct ResolvedImmediateCompletion: Sendable {
        fileprivate let completion: ImmediateCompletion
        fileprivate let response: ResponseToExtension
        fileprivate let availability: CompletionAvailability?
    }

    fileprivate struct CompletionAvailability: Sendable {
        let lease: WalletAccountAvailabilityLease?
        let isBusy: Bool
    }

    struct PreparedApprovedCompletion: Sendable {
        fileprivate let store: ExtensionRequestFileStore
        fileprivate let permit: ExtensionBridge.ApprovedExecutionPermit
        fileprivate let response: ResponseToExtension
        fileprivate let availability: CompletionAvailability

        func releaseAvailability() { availability.lease?.release() }
    }

    enum AdmissionStep: Sendable {
        case completed(ExtensionBridge.EnqueueResult)
        case needsNetwork(SameChainAdmission)
    }

    struct SameChainAdmission: Sendable {
        fileprivate let store: ExtensionRequestFileStore
        fileprivate let ingress: ExtensionBridge.Ingress
        fileprivate let profileIdentifier: UUID?
        fileprivate let authority: RequestAuthoritySnapshot
        fileprivate let chainId: Int
    }

    struct ResolvedSameChainAdmission: Sendable {
        fileprivate let admission: SameChainAdmission
        fileprivate let network: ApprovalNetworkResolution
    }

    private enum AdmissionPhase {
        case prepare(transactionRejection: TransactionParsingError?)
        case resolved(ResolvedSameChainAdmission)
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
        let completeChainAddition: CompleteChainAddition
        let resolveImmediate: ResolveImmediate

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
            completeChainAddition: @escaping CompleteChainAddition = { _ in .failed(.init(messageKey: .somethingWentWrong)) },
            resolveImmediate: @escaping ResolveImmediate = { $0.response(for: $1) }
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

    private enum ProfileRead {
        case state(ValidatedProfile)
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

    private let clock: @Sendable () -> Date
    private let monotonicClock: @Sendable () -> ContinuousClock.Instant
    private let continuousTime: @Sendable () -> TimeInterval
    private let token: @Sendable () -> UUID
    private let revocationEpoch: @Sendable () -> UUID
    private let ethereumNetworkResolver: @Sendable (Int) -> ApprovalNetworkResolution
    private let completeChainAddition: CompleteChainAddition
    private let resolveImmediate: ResolveImmediate
    private let accountAvailability: WalletAccountAvailability.Acquire
    private let catalogOwnedChainIds: Set<Int>
    private let customNetworkArchiveWasCleared: @Sendable () throws -> Bool
    private let customNetworksDidReset: @Sendable () -> Void
    private let networkAvailability: WalletAccountAvailability.AcquireNetwork
    private let files: ExtensionRequestStoreFiles
    private let responses: ExtensionResponseEncoder
    private let codec: Mutex<ExtensionRequestProfileCodec>

    private typealias ProfileState = ExtensionRequestProfile.State
    private typealias Record = ExtensionRequestProfile.Record
    private typealias ValidatedProfile = ExtensionRequestProfile
    private typealias ReceiptIdentity = ExtensionRequestProfile.ReceiptIdentity
    private typealias WriteFailureRecovery = ExtensionRequestStoreFiles.WriteFailureRecovery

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
        monotonicClock = dependencies.monotonicClock
        continuousTime = dependencies.continuousTime
        token = dependencies.token
        revocationEpoch = dependencies.revocationEpoch
        ethereumNetworkResolver = dependencies.ethereumNetworkResolver
        completeChainAddition = dependencies.completeChainAddition
        resolveImmediate = dependencies.resolveImmediate
        accountAvailability = dependencies.accountAvailability
        catalogOwnedChainIds = dependencies.catalogOwnedChainIds
        customNetworkArchiveWasCleared = dependencies.customNetworkArchiveWasCleared
        customNetworksDidReset = dependencies.customNetworksDidReset
        networkAvailability = dependencies.networkAvailability
        files = ExtensionRequestStoreFiles(
            rootURL: rootURL,
            directoryBoundary: directoryBoundary,
            dependencies: dependencies
        )
    }

    private enum AuthorityObservation {
        case snapshot(RequestAuthoritySnapshot), missing, needsRepair, unavailable
    }

    private func configurationAuthorityLocked(_ state: ProfileState, configurationKey: String, includeNonceEpoch: Bool) -> RequestAuthoritySnapshot {
        ExtensionRequestProfile.authoritySnapshot(state, configurationKey: configurationKey,
            ethereumNonceEpoch: includeNonceEpoch ? files.ethereumNonceEpochForConfigurationLocked() : nil)
    }

    private func observeAuthority(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) -> AuthorityObservation {
        files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            let url = files.profileURL(profileIdentifier)
            switch files.regularFileStatusLocked(at: url) {
            case .missing: return .missing
            case .regular: break
            case .unsafe, .unavailable: return .unavailable
            }
            switch observeProfileFileLocked(
                at: url, profileIdentifier: profileIdentifier
            ) {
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
                files.maintainEthereumNoncesLocked()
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
            var profile: ValidatedProfile
            switch observeProfileFileLocked(at: files.profileURL(profileIdentifier), profileIdentifier: profileIdentifier) {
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
            var profile: ValidatedProfile
            switch observeProfileFileLocked(at: files.profileURL(profileIdentifier), profileIdentifier: profileIdentifier) {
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

    private func persistProfileIdentityIfMissing(_ profile: ValidatedProfile) -> Bool {
        switch files.regularFileStatusLocked(at: files.profileURL(profile.state.profileIdentifier)) {
        case .missing: return writeProfileLocked(profile, failureRecovery: .readBack)
        case .regular: return true
        case .unsafe, .unavailable: return false
        }
    }

    func beginAdmission(
        ingress: ExtensionBridge.Ingress,
        profileIdentifier: UUID?,
        transactionRejection: TransactionParsingError? = nil
    ) -> AdmissionStep {
        enqueue(ingress: ingress, profileIdentifier: profileIdentifier, phase: .prepare(transactionRejection: transactionRejection))
    }

    @concurrent
    func resolveAdmission(_ admission: SameChainAdmission) async -> ResolvedSameChainAdmission? {
        guard admission.store === self, !Task.isCancelled else { return nil }
        let network = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [ethereumNetworkResolver] in
                continuation.resume(returning: ethereumNetworkResolver(admission.chainId))
            }
        }
        guard !Task.isCancelled else { return nil }
        return ResolvedSameChainAdmission(admission: admission, network: network)
    }

    func completeAdmission(_ resolved: ResolvedSameChainAdmission) -> ExtensionBridge.EnqueueResult {
        let admission = resolved.admission
        guard admission.store === self else { return .rejected }
        guard case .completed(let result) = enqueue(
            ingress: admission.ingress, profileIdentifier: admission.profileIdentifier, phase: .resolved(resolved)
        ) else { return .unavailable }
        return result
    }

    private func enqueue(
        ingress: ExtensionBridge.Ingress,
        profileIdentifier: UUID?,
        phase: AdmissionPhase
    ) -> AdmissionStep {
        files.withLock(or: .completed(.unavailable)) {
            guard !Task.isCancelled else { return .completed(.unavailable) }
            let startedAt = sampleTime()
            let now = startedAt.wall
            guard ingress.responseOwner.isValid,
                  let ownerDigest = try? ingress.responseOwner.digest(configurationKey: ingress.request.configurationKey)
            else { return .completed(.rejected) }
            var profile: ValidatedProfile
            switch recoverProfileLocked(profileIdentifier: profileIdentifier, startedAt: startedAt, authorize: { snapshot in
                guard let state = snapshot?.state else { return true }
                let attempt = ingress.request.enqueueAttempt
                guard !state.releasedAttempts.contains(where: {
                    $0.enqueueAttempt == attempt && !$0.expired(at: startedAt)
                }) else { return false }
                guard let existing = state.records.first(where: { $0.enqueueAttempt == attempt }) else { return true }
                return existing.responseOwnerDigest == ownerDigest
            }) {
            case .state(let recovered): profile = recovered
            case .missing: return .completed(.rejected)
            case .corrupt, .unavailable: return .completed(.unavailable)
            }

            if let index = profile.state.records.firstIndex(where: {
                $0.enqueueAttempt == ingress.request.enqueueAttempt
            }) {
                let existing = profile.state.records[index]
                guard existing.id == ingress.request.id,
                      existing.configurationKey.utf8.elementsEqual(ingress.request.configurationKey.utf8),
                      existing.responseOwnerDigest == ownerDigest,
                      existing.requestFingerprint == ingress.fingerprint else {
                    return .completed(.rejected)
                }
                guard !profile.deferredEthereumRequests.contains(existing.handle) else { return .completed(.unavailable) }
                let elapsed = continuousTime()
                let now = clock()
                let cutoff = ingress.approvalCutoff(at: now)
                let recoveryOnly = ingress.replayOnly || cutoff <= now ||
                    existing.approvalDeadline(now: now, continuousTime: elapsed) <= now
                if recoveryOnly {
                    guard expireApprovalLocked(in: &profile, at: index, now: now, elapsed: elapsed) else { return .completed(.unavailable) }
                } else if existing.state.isUncommitted, ingress.approvalWindow != nil,
                          profile.state.records[index].shortenApproval(to: cutoff, now: now, continuousTime: elapsed) {
                    guard writeProfileLocked(profile, failureRecovery: .readBack) else { return .completed(.unavailable) }
                }
                guard files.synchronizeProfileLocked(profileIdentifier) else { return .completed(.unavailable) }
                return .completed(.accepted(
                    handle: existing.handle,
                    approvalRequired: !recoveryOnly && existing.state.isActive,
                    authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: existing.configurationKey),
                    admissionKind: .replay,
                    nativeDeliveryNonce: existing.nativeDeliveryNonce
                ))
            }

            let currentAuthority: RequestAuthoritySnapshot
            let nonceIssuanceGeneration: UInt64?
            if case .ethereum(let body) = ingress.request.body, body.method == .signTransaction {
                guard let snapshot = files.recoveryNonceIndexLocked(at: now) else {
                    return .completed(.unavailable)
                }
                if let reservation = snapshot.reservation(for: ingress.request.enqueueAttempt, in: profileIdentifier) {
                    guard reservation.requestFingerprint == ingress.fingerprint else { return .completed(.rejected) }
                    if reservation.reachedCheckpoint {
                        guard ownerDigest == reservation.responseOwnerDigest else {
                            return .completed(.rejected)
                        }
                        if case .rejected = reservation.outcome { return .completed(.submissionRejected) }
                        return .completed(.submissionUnknown)
                    }
                    guard let identity = reservation.activeLock,
                          files.nonceOwnerStatusLocked(handle: reservation.owner, identity: identity) == .unlocked else { return .completed(.unavailable) }
                }
                let issued = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey,
                    ethereumNonceEpoch: snapshot.issuanceEpoch)
                guard ingress.authority.ethereumNonceEpoch == issued.version.ethereumNonceEpoch else {
                    return .completed(.unauthorized(issued, staleNonceEpoch: ingress.authority.context == issued.version.context))
                }
                nonceIssuanceGeneration = snapshot.issuanceGeneration
                currentAuthority = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey,
                    ethereumNonceEpoch: snapshot.recoveryEpoch)
            } else {
                nonceIssuanceGeneration = nil
                currentAuthority = ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)
            }
            guard !ingress.replayOnly else { return .completed(.rejected) }
            guard ingress.approvalCutoff(at: now) > now else { return .completed(.expired) }

            switch ExtensionBridge.admissionDeadlineDisposition(
                ingress.request.admissionDeadline,
                now: now
            ) {
            case .admissible:
                break
            case .expired:
                return .completed(.expired)
            case .invalid:
                return .completed(.rejected)
            }

            guard persistProfileIdentityIfMissing(profile) else { return .completed(.unavailable) }
            guard ExtensionRequestProfile.authorityMatches(ingress.authority, current: currentAuthority.version,
                                   provider: ingress.request.provider, requestName: ingress.request.name),
                  ExtensionRequestProfile.requestIsAuthorized(ingress.request, by: currentAuthority) else {
                return .completed(.unauthorized(ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)))
            }
            if case .prepare(let rejection?) = phase { return .completed(.invalidTransaction(rejection)) }
            if case .resolved(let resolved) = phase {
                let admission = resolved.admission
                guard ExtensionRequestProfile.authorityMatches(
                    admission.authority.version, current: currentAuthority.version, provider: .ethereum
                ), admission.authority.ethereumAccount == currentAuthority.ethereumAccount,
                   admission.authority.ethereumChainId == currentAuthority.ethereumChainId else {
                    return .completed(.unauthorized(ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: ingress.request.configurationKey)))
                }
            }
            guard ExtensionRequestProfile.pinOrigin(in: &profile.state, configurationKey: ingress.request.configurationKey, now: now) else {
                return .completed(.originCapacityReached)
            }
            if ingress.request.name == "switchAccount", ingress.request.provider == .unknown {
                let switches = profile.state.records.lazy.filter(profile.isOutstandingManualSwitch)
                if let existing = switches.last(where: {
                    $0.configurationKey == ingress.request.configurationKey && $0.responseOwnerDigest == ownerDigest
                }) {
                    guard files.synchronizeProfileLocked(profileIdentifier) else { return .completed(.unavailable) }
                    return .completed(.accepted(
                        handle: existing.handle,
                        approvalRequired: existing.state.isActive,
                        authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: existing.configurationKey),
                        admissionKind: .coalesced,
                        nativeDeliveryNonce: existing.nativeDeliveryNonce
                    ))
                }
                if switches.count >= ExtensionBridge.maximumRequests {
                    return .completed(.manualSwitchCapacityReached)
                }
            }

            let active = profile.state.records.filter(\.state.isActive)
            guard active.count < ExtensionBridge.maximumRequests,
                  active.filter({
                      $0.configurationKey == ingress.request.configurationKey
                  }).count <
                    ExtensionBridge.maximumRequestsPerHost else {
                return .completed(.rejected)
            }

            guard let boundRequest = ExtensionRequestProfileCodec.bind(ingress, authority: currentAuthority) else {
                return .completed(.rejected)
            }
            let sameChainTarget = EthereumDappRequestProcessor.sameChainSwitchTarget(for: boundRequest.request)
            if case .prepare = phase, let chainId = sameChainTarget {
                return .needsNetwork(SameChainAdmission(store: self, ingress: ingress, profileIdentifier: profileIdentifier,
                    authority: currentAuthority, chainId: chainId))
            }
            if case .resolved(let resolved) = phase {
                guard sameChainTarget == resolved.admission.chainId else { return .completed(.rejected) }
                if case .unavailable = resolved.network { return .completed(.unavailable) }
            }
            guard let requestToken = uniqueToken(in: profile.state),
                  let nativeDeliveryNonceValue = uniqueToken(in: profile.state, excluding: requestToken) else {
                return .completed(.rejected)
            }
            let immediateResponseData: Data?
            if case .resolved(let resolved) = phase,
               let response = EthereumDappRequestProcessor.sameChainSwitchResponse(
                for: boundRequest.request, network: resolved.network
               ) {
                guard let data = responses.boundedResponseData(response, request: boundRequest.request) else {
                    return .completed(.unavailable)
                }
                immediateResponseData = data
            } else {
                immediateResponseData = nil
            }

            let admissionContinuousTime = continuousTime()
            let admissionNow = clock()
            let approvalCutoff = ingress.approvalCutoff(at: admissionNow)
            guard approvalCutoff > admissionNow else { return .completed(.expired) }
            switch ExtensionBridge.admissionDeadlineDisposition(
                ingress.request.admissionDeadline, now: admissionNow
            ) {
            case .admissible:
                break
            case .expired:
                return .completed(.expired)
            case .invalid:
                return .completed(.rejected)
            }

            guard admissionContinuousTime.isFinite, admissionContinuousTime >= 0 else { return .completed(.unavailable) }
            var record = Record(
                id: ingress.request.id,
                profileIdentifier: profileIdentifier,
                enqueueAttempt: ingress.request.enqueueAttempt,
                requestToken: requestToken,
                responseOwnerDigest: ownerDigest,
                purpose: .init(provider: ingress.request.provider, name: ingress.request.name),
                configurationKey: ingress.request.configurationKey,
                requestFingerprint: ingress.fingerprint,
                authority: currentAuthority.version,
                nonceIssuanceGeneration: nonceIssuanceGeneration,
                admissionCreatedAt: admissionNow,
                admissionContinuousTime: admissionContinuousTime,
                approvalCutoff: approvalCutoff,
                approvalLifetime: approvalCutoff.timeIntervalSince(admissionNow),
                createdAt: admissionNow,
                state: .pending(request: boundRequest.payload, approval: .unowned),
                nativeDeliveryNonce: .init(value: nativeDeliveryNonceValue)
            )
            if let immediateResponseData {
                record.complete(response: immediateResponseData, at: admissionNow)
            }
            guard !Task.isCancelled else { return .completed(.unavailable) }
            guard let retiredHandles = profile.admit(record) else { return .completed(.rejected) }
            guard let data = ExtensionRequestProfileCodec.profileData(profile) else {
                return .completed(.unavailable)
            }
            let publicationTime = clock()
            guard approvalCutoff > publicationTime, ingress.approvalCutoff(at: publicationTime) > publicationTime else {
                return .completed(.expired)
            }
            switch ExtensionBridge.admissionDeadlineDisposition(
                ingress.request.admissionDeadline, now: publicationTime
            ) {
            case .admissible:
                break
            case .expired:
                return .completed(.expired)
            case .invalid:
                return .completed(.rejected)
            }
            guard !Task.isCancelled else { return .completed(.unavailable) }
            guard publishProfileLocked(
                data, profileIdentifier: profileIdentifier, failureRecovery: .readBack
            ) else {
                return .completed(.unavailable)
            }
            for handle in retiredHandles {
                files.removeOperationLockLocked(handle: handle)

            }
            return .completed(.accepted(
                handle: record.handle,
                approvalRequired: record.state.isActive,
                authority: ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: record.configurationKey),
                admissionKind: .new,
                nativeDeliveryNonce: record.nativeDeliveryNonce
            ))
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

    private func withRecoveredRecord<Result>(
        _ handle: RequestHandle, missing: Result, unavailable: Result,
        read: (ValidatedProfile, Int) -> Result
    ) -> Result {
        files.withLock(or: unavailable) {
            guard case .state(let profile) = recoverProfileLocked(handle: handle) else { return unavailable }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else { return missing }
            return read(profile, index)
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

    func load(handle: RequestHandle) -> ExtensionBridge.SnapshotResult {
        withRecoveredRecord(handle, missing: .missing, unavailable: .unavailable) { profile, index in
            guard let snapshot = self.snapshot(
                profile.state.records[index],
                request: profile.request(for: profile.state.records[index]),
                sequence: index,
                isManualSwitch: profile.state.records[index].purpose == .manualSwitch
            ) else { return .unavailable }
            return .found(snapshot)
        }
    }

    func responseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseStatusResult {
        let profile: ValidatedProfile
        switch observeProfile(
            profileIdentifier: handle.profileIdentifier
        ) {
        case .state(let loaded): profile = loaded
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
        guard let record = profile.state.records.first(where: {
            $0.handle == handle && $0.configurationKey == configurationKey && access.authorizes($0)
        }) else {
            return .missing
        }
        if case .completed = record.state { return .ready }
        if case .document = access, record.nonceIssuanceGeneration != nil { return .ethereumTransfer }
        return .pending
    }

    func authorizeResponseAccess(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseAccessResult {
        files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            authorizeResponseAccessLocked(handle: handle, configurationKey: configurationKey, access: access)
        }
    }

    private func authorizeResponseAccessLocked(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseAccessResult {
        switch observeProfileFileLocked(
            at: files.profileURL(handle.profileIdentifier), profileIdentifier: handle.profileIdentifier,
            recoverAuthority: true
        ) {
        case .state(let profile):
            guard let record = profile.state.records.first(where: {
                $0.handle == handle && $0.configurationKey == configurationKey
            }), access.authorizes(record) else { return .missing }
            return .authorized
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
    }

    func claim(
        handle: RequestHandle, transactionReview: ExtensionBridge.TransactionNonceReview? = nil
    ) -> ExtensionBridge.ApprovalClaimResult {
        files.withLock(or: .unavailable) {
            guard case .state(var profile) = recoverProfileLocked(handle: handle) else { return .unavailable }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .missing
            }
            switch profile.state.records[index].state {
            case .pending(_, let approval):
                guard case .unowned = approval else {
                    return .executing
                }
                if let transactionReview, !transactionReview.binding.matches(profile.state.records[index]) { return .missing }
                guard let lease = files.acquireOperationLeaseLocked(for: profile.state.records[index]),
                      let claimID = nextID(excluding: handle.token.value) else {
                    return .unavailable
                }
                guard ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                    lease.release()
                    return .missing
                }
                let start = monotonicClock()
                let now = clock()
                let parsed: SafariRequest
                let deadline: ExtensionBridge.ClaimDeadline
                switch profile.transitionExpiredPending(at: index, now: now, continuousTime: continuousTime(), responses: responses) {
                case .active(let request, let cutoff):
                    parsed = request
                    deadline = .init(now: now, cutoff: cutoff, start: start, clock: monotonicClock)
                case .expired:
                    lease.release()
                    guard writeProfileLocked(profile, failureRecovery: .readBack) else { return .unavailable }
                    files.removeOperationLockLocked(handle: handle)
                    return .responded
                case .unavailable:
                    lease.release()
                    return .unavailable
                }
                guard profile.state.records[index].claim(id: claimID, approval: .ordinary(deadline: deadline.wall), transactionReview: transactionReview),
                      writeProfileLocked(profile) else {
                    lease.release()
                    return .unavailable
                }
                return .claimed(.init(
                    record: profile.state.records[index],
                    request: parsed,
                    value: claimID,
                    lease: lease, authority: .ordinary(deadline: deadline.wall), deadline: deadline
                ))
            case .claimed, .broadcastPrepared:
                return .executing
            case .completed:
                return .responded
            }
        }
    }

    func recordNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        owner: NativeDeliveryOwner
    ) -> ExtensionBridge.StoreMutationResult {
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: nativeDeliveryNonce,
            owner: owner
        )
        return files.withLock(or: .retryablePersistenceFailure) {
            guard case .state(var profile) = recoverProfileLocked(handle: handle) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .ownershipLost
            }
            switch profile.state.records[index].recordDeliveryReceipt(receipt) {
            case .ownershipLost: return .ownershipLost
            case .unchanged: return synchronizedMutationResultLocked(handle.profileIdentifier)
            case .changed: break
            }
            return writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    func clearNativeDeliveryReceipt(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.StoreMutationResult {
        return files.withLock(or: .retryablePersistenceFailure) {
            guard case .state(var profile) = recoverProfileLocked(handle: handle) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .ownershipLost
            }
            switch profile.state.records[index].clearDeliveryReceipt(
                nonce: nativeDeliveryNonce, runtimeInstanceIdentifier: runtimeInstanceIdentifier
            ) {
            case .ownershipLost: return .ownershipLost
            case .unchanged: return synchronizedMutationResultLocked(handle.profileIdentifier)
            case .changed: break
            }
            return writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    func interruptNativeApproval(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.NativeInterruptionResult {
        files.withLock(or: .retryablePersistenceFailure) {
            func ownsReceipt(_ record: Record) -> Bool {
                record.handle == handle && record.nativeDeliveryReceipt?.matches(
                    nativeDeliveryNonce: nativeDeliveryNonce,
                    runtimeInstanceIdentifier: runtimeInstanceIdentifier
                ) == true
            }
            guard case .state(var profile) = reconcileProfileAuthorityLocked(
                handle: handle,
                interrupting: ownsReceipt
            ) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .ownershipLost
            }
            if case .completed(_, let response, _) = profile.state.records[index].state {
                guard files.synchronizeProfileLocked(handle.profileIdentifier) else {
                    return .retryablePersistenceFailure
                }
                if let terminal = ExtensionRequestProfileCodec.decodeResponseData(response, id: handle.id),
                   case .error(let error) = terminal.payload,
                   error == ProviderResponseError.approvalInterrupted.rendered(using: responses.messages) {
                    return .interrupted
                }
                return .responseReady
            }
            guard ownsReceipt(profile.state.records[index]) else { return .ownershipLost }
            let hasBroadcastCheckpoint: Bool
            let record = profile.state.records[index]
            if case .broadcastPrepared = record.state {
                hasBroadcastCheckpoint = true
                if files.operationLockStatusLocked(handle: handle) == .unlocked {
                    observeReleasedBroadcastOwnerLocked(profile.state.records[index])
                }
            } else {
                hasBroadcastCheckpoint = false
            }
            guard profile.interruptNativeRecord(at: index, now: clock(), responses: responses),
                  writeProfileLocked(profile, failureRecovery: .readBack) else {
                return .retryablePersistenceFailure
            }
            if case .broadcastPrepared(let claimID, let request, let stored, _) = record.state, request.provider == .ethereum,
               let json = ExtensionRequestProfileCodec.responseJSON(stored, id: handle.id),
               let hash = ExtensionRequestProfileCodec.checkpointHash(in: json),
               responses.ethereumJournalResponse(.uncertain(hash), id: handle.id) == stored {
                _ = updateBroadcastNonceLocked(.publishedUnknown(hash: hash, digest: Data(SHA256.hash(data: stored)),
                    fingerprint: record.requestFingerprint), handle: handle, claimID: claimID)
            }
            files.removeOperationLockLocked(handle: handle)

            return hasBroadcastCheckpoint ? .responseReady : .interrupted
        }
    }

    func claimNativeExecution(consent: ReviewConsent) -> ExtensionBridge.NativeExecutionClaimResult {
        let handle = consent.binding.handle
        let approvedAt = consent.approvedAt
        return files.withLock(or: .unavailable) {
            guard case .state(var profile) = recoverProfileLocked(handle: handle) else { return .unavailable }
            guard let index = profile.state.records.firstIndex(where: {
                $0.handle == handle
            }) else { return .missing }
            switch profile.state.records[index].state {
            case .pending(_, let pendingApproval):
                guard case .delivered(let receipt) = pendingApproval,
                      receipt == consent.nativeReceipt,
                      consent.binding.matchesRequest(profile.state.records[index]) else { return .ownershipLost }
                guard consent.authorizationIsAvailable else { return .reviewRequired }
                guard consent.binding.matches(profile.state.records[index]) else { return .ownershipLost }
                let start = monotonicClock()
                let elapsed = continuousTime()
                let now = clock()
                guard approvedAt.timeIntervalSince1970.isFinite,
                      approvedAt >= profile.state.records[index].createdAt,
                      approvedAt <= now,
                      ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                    return .ownershipLost
                }
                if let limit = consent.nativeDeadline, profile.state.records[index].remainingApprovalLifetime(at: elapsed) > 0 {
                    let cutoff = now.addingTimeInterval(max(0, limit.remaining))
                    _ = profile.state.records[index].shortenApproval(to: cutoff, now: now, continuousTime: elapsed)
                }
                let parsedRequest: SafariRequest
                let deadline: ExtensionBridge.ClaimDeadline
                switch profile.transitionExpiredPending(at: index, now: now, continuousTime: elapsed, responses: responses) {
                case .active(let request, let cutoff):
                    parsedRequest = request
                    deadline = .init(now: now, cutoff: cutoff, start: start, clock: monotonicClock)
                case .expired:
                    return writeProfileLocked(profile, failureRecovery: .readBack)
                        ? .ownershipLost
                        : .unavailable
                case .unavailable:
                    return .unavailable
                }
                let approval = Record.NativeApproval(approvedAt: approvedAt, receipt: receipt)
                let executionContext = NativeExecutionContext(
                    revisions: profile.state.records[index].revisions,
                    observedAt: now,
                    executionDeadline: deadline.wall
                )
                guard let claimID = nextID(excluding: handle.token.value),
                      let lease = files.acquireOperationLeaseLocked(for: profile.state.records[index]) else {
                    return .unavailable
                }
                guard profile.state.records[index].claim(id: claimID, approval: .native(approval, context: executionContext)),
                      writeProfileLocked(profile) else {
                    lease.release()
                    return .unavailable
                }
                let claim = ExtensionBridge.ApprovalClaim(
                    record: profile.state.records[index],
                    request: parsedRequest,
                    value: claimID,
                    lease: lease,
                    authority: .native(approvedAt: approval.approvedAt, context: executionContext),
                    deadline: deadline,
                    nativeConsent: consent
                )
                return .claimed(claim)
            case .claimed, .broadcastPrepared:
                return .executing
            case .completed:
                return .responded
            }
        }
    }

    func abandon(
        claim: ExtensionBridge.ApprovalClaim,
        discardPopupNonce: Bool = false
    ) -> ExtensionBridge.StoreMutationResult {
        if discardPopupNonce, claim.replacementNonceOnAbandon != claim.replacementNonceAfterAuthenticationCancellation {
            return files.withLock(or: .retryablePersistenceFailure) {
                guard claim.lifecycle.isPreparing, case .ordinary = claim.authority else { return .ownershipLost }
                guard case .state(var profile) = recoverProfileLocked(handle: claim.handle) else {
                    return .retryablePersistenceFailure
                }
                guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                      case .claimed(let claimID, _, .ordinary) = profile.state.records[index].state,
                      claim.matches(handle: claim.handle, value: claimID) else { return .ownershipLost }
                profile.state.records[index].replacementNonce = claim.replacementNonceAfterAuthenticationCancellation
                guard profile.state.records[index].restorePendingClaim(),
                      writeProfileLocked(profile, failureRecovery: .readBack) else { return .retryablePersistenceFailure }
                claim.releaseUnapproved()
                files.removeOperationLockLocked(handle: claim.handle)
                return .persisted
            }
        }
        guard claim.lifecycle.closeUnapproved() else { return .ownershipLost }
        return recoverAbandoned(claim, pendingNonce: claim.replacementNonceOnAbandon)
    }

    func returnToReview(
        claim: ExtensionBridge.ApprovalClaim,
        consent: ReviewConsent,
        preservingReplacementNonce: Bool = false
    ) -> ExtensionBridge.StoreMutationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            guard claim.lifecycle.isPreparing, claim.lifecycle.wasNeverAuthorized,
                  claim.matchesConsent(consent) else { return .ownershipLost }
            guard case .state(var profile) = recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            let now = clock()
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                  profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: profile.state.records[index], in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  now < claim.request.admissionDeadline else { return .ownershipLost }
            if preservingReplacementNonce || profile.state.records[index].replacementNonce != nil || profile.state.records[index].claimedReviewNonce != nil {
                let replacement = ReplacementNonce(consent: consent)
                guard case .transaction(let execution) = consent.decision,
                      execution.approvedAccount == profile.state.records[index].authorizedAccount,
                      execution.nonceIsAutomatic || replacement != nil else { return .ownershipLost }
                profile.state.records[index].replacementNonce = replacement
            }
            claim.lifecycle.nativeConsent?.invalidateAuthorization()
            consent.invalidateAuthorization()
            guard profile.state.records[index].returnToReview(),
                  writeProfileLocked(profile, failureRecovery: .readBack) else {
                return .retryablePersistenceFailure
            }
            claim.releaseUnapproved()
            files.removeOperationLockLocked(handle: claim.handle)
            return .persisted
        }
    }

    func beginImmediateCompletion(
        handle: RequestHandle,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        beginImmediateCompletion(handle: handle, expectedReceipt: nil, expectedBinding: expectedBinding, resolution: resolution)
    }

    func beginNativeImmediateCompletion(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        beginImmediateCompletion(
            handle: handle,
            expectedReceipt: .init(
                nativeDeliveryNonce: nativeDeliveryNonce,
                runtimeInstanceIdentifier: runtimeInstanceIdentifier
            ),
            expectedBinding: expectedBinding,
            resolution: resolution
        )
    }

    func completeImmediate(_ completion: ImmediateCompletion) -> ExtensionBridge.StoreMutationResult {
        do {
            guard let resolved = try resolvedImmediateCompletion(completion) else { return .ownershipLost }
            return commitImmediateCompletion(resolved)
        } catch {
            return Task.isCancelled ? .ownershipLost : .retryablePersistenceFailure
        }
    }

    private func resolvedImmediateCompletion(_ completion: ImmediateCompletion) throws -> ResolvedImmediateCompletion? {
        guard completion.store === self,
              let response = try resolveImmediate(completion.resolution, completion.binding.request) else { return nil }
        return ResolvedImmediateCompletion(completion: completion, response: response, availability: nil)
    }

    @concurrent
    func resolveImmediateCompletion(_ completion: ImmediateCompletion) async throws -> ResolvedImmediateCompletion? {
        guard completion.store === self, !Task.isCancelled else { return nil }
        let resolved: ResolvedImmediateCompletion? = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(with: Result { try resolvedImmediateCompletion(completion) })
            }
        }
        guard let resolved else { return nil }
        return ResolvedImmediateCompletion(completion: completion, response: resolved.response,
            availability: prepareAvailability(for: resolved.response, request: completion.binding.request))
    }

    func commitImmediateCompletion(_ resolved: ResolvedImmediateCompletion) -> ExtensionBridge.StoreMutationResult {
        let completion = resolved.completion
        guard completion.store === self else {
            resolved.availability?.lease?.release()
            return .ownershipLost
        }
        defer { if case .claim(let claim) = completion.ownership { claim.releaseUnapproved() } }
        let availability = resolved.availability ?? prepareAvailability(for: resolved.response, request: completion.binding.request)
        defer { availability.lease?.release() }
        guard !Task.isCancelled else { return .ownershipLost }
        guard !availability.isBusy else { return .retryablePersistenceFailure }
        switch completion.ownership {
        case .pending(let expectedReceipt):
            return finish(binding: completion.binding, expectedReceipt: expectedReceipt, response: resolved.response,
                          availability: availability.lease)
        case .claim(let claim):
            return files.withLock(or: .retryablePersistenceFailure) {
                completeUnapprovedLocked(claim: claim, response: resolved.response, availability: availability.lease)
            }
        }
    }

    func reject(
        handle: RequestHandle
    ) -> ExtensionBridge.StoreMutationResult {
        reject(handle: handle, expectedReceipt: nil)
    }

    func rejectNativeDelivery(
        handle: RequestHandle,
        nativeDeliveryNonce: NativeDeliveryNonce,
        runtimeInstanceIdentifier: UUID
    ) -> ExtensionBridge.StoreMutationResult {
        reject(
            handle: handle,
            expectedReceipt: .init(
                nativeDeliveryNonce: nativeDeliveryNonce,
                runtimeInstanceIdentifier: runtimeInstanceIdentifier
            )
        )
    }

    private func reject(
        handle: RequestHandle,
        expectedReceipt: ReceiptIdentity?
    ) -> ExtensionBridge.StoreMutationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            let startedAt = sampleTime()
            guard case .state(var profile) = recoverProfileLocked(handle: handle, startedAt: startedAt) else { return .retryablePersistenceFailure }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }),
                  let request = profile.request(for: profile.state.records[index]),
                  case .pending = profile.state.records[index].state,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt,
                    expected: expectedReceipt
                  ) else {
                return .ownershipLost
            }
            let response = ResponseToExtension(
                for: request,
                payload: .error(.userRejected)
            )
            guard let data = responses.boundedResponseData(response, request: request) else {
                return .retryablePersistenceFailure
            }
            profile.complete(at: index, response: data, date: startedAt.wall)
            return writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    private func boundRecordIndex(
        for binding: ExtensionBridge.RequestBinding,
        in profile: ProfileState
    ) -> Int? {
        guard let index = profile.records.firstIndex(where: { $0.handle == binding.handle }),
              binding.matches(profile.records[index]) else { return nil }
        return index
    }

    private func authorizesCurrentClaim(
        _ claim: ExtensionBridge.ApprovalClaim,
        record: Record,
        in profile: ProfileState,
        at now: Date,
        isCancelled: Bool
    ) -> Bool {
        guard case .claimed(let claimID, _, _) = record.state,
              claim.matches(handle: record.handle, value: claimID),
              claim.binding.matches(record),
              !claim.deadline.hasElapsed,
              now < record.approvalDeadline(now: now, continuousTime: continuousTime()),
              ExtensionRequestProfile.authorityIsCurrent(record, in: profile),
              record.authorizesExecution(authority: claim.authority, now: now, isCancelled: isCancelled)
        else { return false }
        return true
    }

    func authorize(
        claim: ExtensionBridge.ApprovalClaim,
        approval: ResolvedDappApproval
    ) -> ExtensionBridge.AuthorizeExecutionResult {
        files.withLock(or: .retryablePersistenceFailure) {
            guard claim.lifecycle.isPreparing, approval.authorizationIsAvailable,
                  approval.binding == claim.binding,
                  approval.approvedAt.timeIntervalSince1970.isFinite,
                  approval.nativeReceipt == claim.nativeReceipt,
                  claim.lifecycle.nativeConsent.map({ approval.sharesAuthorization(with: $0) }) ?? true
            else { return .ownershipLost }
            guard case .state(var profile) = recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            let now = clock()
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else { return .ownershipLost }
            let record = profile.state.records[index]
            guard approval.approvedAt >= record.createdAt,
                  approval.approvedAt <= now,
                  record.nativeDeliveryReceipt == claim.nativeReceipt,
                  record.claimedApproval?.authority.isWithinClaimLifetime(at: now) == true,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  )
            else { return .ownershipLost }
            if case .native(let approvedAt, _) = claim.authority,
               approvedAt != approval.approvedAt { return .ownershipLost }
            guard preflightIsCurrent(approval) else { return .preflightExpired }
            if case .signing(let account, .ethereumTransaction(let transaction, let network)) = approval.kind {
                guard let nonce = transaction.nonceValue,
                      let address = EthereumCodec.parseAddress(account.normalizedAddress) else {
                    return .ownershipLost
                }
                let latest = approval.replacementNonce
                guard transaction.nonceIsAutomatic || latest != nil else { return .ownershipLost }
                let key = ExtensionRequestStoreFiles.EthereumNonceKey(chainID: network.network.chainId, address: address, nonce: nonce.toData(minLength: 32))
                guard let lockFile = claim.lifecycle.heldFileMetadata else { return .ownershipLost }
                do {
                    let reservation = ExtensionRequestStoreFiles.EthereumNonceOperation.reserve(
                        key: key, automatic: transaction.nonceIsAutomatic, attempt: record.enqueueAttempt, fingerprint: record.requestFingerprint,
                        responseOwnerDigest: record.responseOwnerDigest,
                        admissionDeadline: claim.request.admissionDeadline, authority: record.authority, lockFile: .init(lockFile))
                    let acquired = try files.updateEthereumNonceLocked(reservation, handle: claim.handle, claimID: claim.lifecycle.value)
                    if (!acquired || record.replacementNonce != nil || record.claimedReviewNonce != nil),
                       record.replacementNonce != latest {
                        profile.state.records[index].replacementNonce = latest
                        if !writeProfileLocked(profile, failureRecovery: .readBack) {
                            guard !acquired, let latest, let saved = record.replacementNonce,
                                  saved.nonce == latest.nonce, saved.networkDigest == latest.networkDigest else { return .retryablePersistenceFailure }
                        }
                    }
                    guard preflightIsCurrent(approval) else { return .preflightExpired }
                    guard acquired else { return .nonceConflict }
                } catch { return .retryablePersistenceFailure }
            }
            guard claim.allowsExecution(at: clock(), isCancelled: Task.isCancelled) else { return .ownershipLost }
            guard claim.lifecycle.authorize(approval, preflightIsCurrent: { self.preflightIsCurrent(approval) }) else {
                return preflightIsCurrent(approval) ? .ownershipLost : .preflightExpired
            }
            return .authorized(.init(claim: claim, approval: approval, clock: clock, authorityStore: self,
                replacementNonceOnAbandon: profile.state.records[index].replacementNonce))
        }
    }

    fileprivate func preflightIsCurrent(_ approval: ResolvedDappApproval) -> Bool {
        approval.preflightIsCurrent(at: monotonicClock())
    }

    fileprivate func withCurrentAuthority<Result>(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        _ operation: () throws -> Result
    ) rethrows -> Result? {
        try files.withLockIfAvailable { () throws -> Result? in
            let claim = permit.claim
            guard case .state(let profile) = recoverProfileLocked(handle: claim.handle) else { return nil }
            let now = clock()
            guard claim.lifecycle.isSigningAuthorized(now: now),
                  let index = boundRecordIndex(for: claim.binding, in: profile.state),
                  profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: profile.state.records[index], in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  )
            else { return nil }
            return try operation()
        } ?? nil
    }

    func prepareBroadcast(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        broadcast: PreparedBroadcast
    ) -> ExtensionBridge.BroadcastPreparationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            let claim = permit.claim
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  let recovery = broadcast.recoveryCompletion(for: permit),
                  let recoveryResponse = recovery.response(for: permit),
                  let responseData = responses.exactResponseData(recoveryResponse) else {
                return .ownershipLost
            }
            guard case .state(var profile) = recoverProfileLocked(handle: permit.handle) else { return .retryablePersistenceFailure }
            guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else {
                return .ownershipLost
            }
            switch profile.state.records[index].state {
            case .claimed:
                let authorizationTime = clock()
                guard permit.isExecuting,
                      authorizesCurrentClaim(
                          claim, record: profile.state.records[index], in: profile.state,
                          at: authorizationTime, isCancelled: Task.isCancelled
                      ),
                      profile.state.records[index].prepareBroadcast(recoveryResponse: responseData) else {
                    return .ownershipLost
                }
                guard writeProfileLocked(profile) else { return .retryablePersistenceFailure }
            case .broadcastPrepared(let claimID, _, let existing, _):
                guard claim.matches(handle: permit.handle, value: claimID),
                      existing == responseData else { return .ownershipLost }
                guard files.synchronizeProfileLocked(permit.handle.profileIdentifier) else {
                    return .retryablePersistenceFailure
                }
            case .pending, .completed:
                return .ownershipLost
            }
            var nonceLock: FileHandle?
            if case .ethereum(_, let hash, _) = broadcast.transaction {
                do {
                    guard let lock = try files.nonceBroadcastLock(exclusive: false) else { throw CocoaError(.fileLocking) }
                    nonceLock = lock
                    _ = try files.updateEthereumNonceLocked(.checkpoint(transactionHash: hash), handle: permit.handle, claimID: claim.lifecycle.value)
                } catch {
                    guard let failure = persistNotSubmittedLocked(transactionHash: hash, record: profile.state.records[index])
                    else { return .retryablePersistenceFailure }
                    let completion = publishCompletionLocked(profile: &profile, index: index, responseData: failure, completedAt: clock()) {
                        permit.releaseLease(includingCheckpoint: false)
                    }
                    switch completion {
                    case .persisted: return .notSubmitted
                    case .ownershipLost: return .ownershipLost
                    case .retryablePersistenceFailure: return .retryablePersistenceFailure
                    }
                }
            }
            guard let dispatch = permit.checkpoint(broadcast: broadcast, nonceLock: nonceLock) else { return .ownershipLost }
            return .prepared(dispatch)
        }
    }

    func beginImmediateCompletion(
        claim: ExtensionBridge.ApprovalClaim,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        guard claim.lifecycle.canCompleteUnapproved else { return .completed(.ownershipLost) }
        return .needsResolution(ImmediateCompletion(
            store: self, binding: claim.binding, ownership: .claim(claim), resolution: resolution
        ))
    }

    func attemptCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) -> ApprovedCompletionAttempt {
        guard let prepared = preparedApprovedCompletion(permit: permit, result: result) else { return .finished(.ownershipLost) }
        return attemptCompletion(prepared)
    }

    @concurrent
    func prepareApprovedCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) async -> PreparedApprovedCompletion? {
        preparedApprovedCompletion(permit: permit, result: result)
    }

    private func preparedApprovedCompletion(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        result: ApprovedCompletion
    ) -> PreparedApprovedCompletion? {
        guard let response = result.response(for: permit) else { return nil }
        let network: EthereumNetwork?
        if case .accountSelection(_, let selection) = permit.approval.kind, case .accounts = response.mutation {
            network = selection.network
        } else {
            network = nil
        }
        return PreparedApprovedCompletion(store: self, permit: permit, response: response,
            availability: prepareAvailability(for: response, request: permit.request, network: network))
    }

    func attemptCompletion(_ prepared: PreparedApprovedCompletion) -> ApprovedCompletionAttempt {
        defer { prepared.releaseAvailability() }
        guard prepared.store === self else { return .finished(.ownershipLost) }
        let permit = prepared.permit
        let availability = prepared.availability
        let attempt: ApprovedCompletionAttempt = files.withExistingStoreLock(
            unavailable: .storageUnavailable(for: permit),
            missing: prepared.response.provider == .ethereum && permit.claim.lifecycle.checkpointedBroadcast != nil ? .retry : .finished(.ownershipLost),
            busy: .retry, withoutProfileDirectory: { status in
                let result: ApprovedCompletionAttempt = status == .missing ? .finished(.ownershipLost) : .storageUnavailable(for: permit)
                return self.completeWithoutProfileLocked(permit: permit, response: prepared.response, otherwise: result)
            }
        ) {
            completeApprovedLocked(permit: permit, response: prepared.response,
                                   availability: availability.lease, availabilityBusy: availability.isBusy)
        }
        if case .finished = attempt { permit.releaseLease() }
        return attempt
    }

    private func completeUnapprovedLocked(
        claim: ExtensionBridge.ApprovalClaim,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?
    ) -> ExtensionBridge.StoreMutationResult {
        guard claim.lifecycle.wasNeverAuthorized else { return .ownershipLost }
        if claim.lifecycle.isClosed {
            return observeClosedCompletionLocked(binding: claim.binding)
        }
        guard case .state(var profile) = recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
        guard let index = boundRecordIndex(for: claim.binding, in: profile.state) else { return .ownershipLost }
        let record = profile.state.records[index]
        switch record.state {
        case .claimed:
            let now = clock()
            guard claim.lifecycle.isPreparing,
                  record.nativeDeliveryReceipt == claim.nativeReceipt,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  let request = profile.request(for: record) else { return .ownershipLost }
            let response = checkedResponse(response, request: request, availability: availability)
            let completedAt = clock()
            guard claim.lifecycle.isPreparing,
                  authorizesCurrentClaim(claim, record: record, in: profile.state,
                                         at: completedAt, isCancelled: Task.isCancelled),
                  let responseData = responses.boundedResponseData(response, request: request),
                  profile.applyAuthorityEffect(response, record: record, now: completedAt, responses: responses) else { return .ownershipLost }
            return publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: completedAt) {
                claim.lifecycle.closeUnapproved()
            }
        case .completed:
            return synchronizedMutationResultLocked(claim.handle.profileIdentifier)
        case .pending, .broadcastPrepared:
            return .ownershipLost
        }
    }

    private func completeWithoutProfileLocked(
        permit: ExtensionBridge.ApprovedExecutionPermit, response: ResponseToExtension, otherwise result: ApprovedCompletionAttempt
    ) -> ApprovedCompletionAttempt {
        let claim = permit.claim
        guard claim.lifecycle.checkpointedBroadcast != nil, response.provider == .ethereum,
              let data = responses.boundedResponseData(response, request: permit.request),
              let settlement = broadcastSettlement(response, data: data, permit: permit) else { return result }
        do {
            guard try files.settleVerifiedBroadcastLocked(settlement, handle: claim.handle, fingerprint: claim.binding.fingerprint)
            else { return result }
        } catch { return .retry }
        if case .finished = result, permit.releaseLease() { files.removeOperationLockLocked(handle: claim.handle) }
        return result
    }

    private func completeApprovedLocked(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?,
        availabilityBusy: Bool
    ) -> ApprovedCompletionAttempt {
        let claim = permit.claim
        if claim.lifecycle.isClosed {
            return .finished(observeClosedCompletionLocked(binding: claim.binding))
        }
        var profile: ValidatedProfile
        switch recoverProfileLocked(profileIdentifier: claim.handle.profileIdentifier) {
        case .state(let recovered): profile = recovered
        case .unavailable: return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .storageUnavailable(for: permit))
        case .missing, .corrupt: return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .finished(.retryablePersistenceFailure))
        }
        guard let index = profile.state.records.firstIndex(where: claim.binding.matchesRequest) else {
            return completeWithoutProfileLocked(permit: permit, response: response, otherwise: .finished(.ownershipLost))
        }
        var record = profile.state.records[index]
        if profile.deferredEthereumRequests.contains(claim.handle) {
            guard let checkpoint = claim.lifecycle.checkpointedBroadcast else { return .finished(.retryablePersistenceFailure) }
            guard profile.ethereumRequestsWithoutEvidence.contains(claim.handle) else { return .retry }
            guard case .ethereum = checkpoint.transaction, let payload = record.state.request,
                  let fallback = checkpoint.recoveryCompletion(for: permit)?.response(for: permit),
                  let data = responses.exactResponseData(fallback) else { return .finished(.ownershipLost) }
            switch record.state {
            case .pending, .claimed:
                record.state = .broadcastPrepared(claimID: claim.lifecycle.value, request: payload,
                    recoveryResponse: data, approval: record.claimedApproval?.broadcast ?? .ordinary)
            case .broadcastPrepared(let claimID, _, let recovery, _):
                guard claimID == claim.lifecycle.value, recovery == data else { return .finished(.ownershipLost) }
            case .completed: return .finished(.ownershipLost)
            }
        }
        switch record.state {
        case .claimed:
            let now = clock()
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  permit.isExecuting,
                  authorizesCurrentClaim(
                      claim, record: record, in: profile.state,
                      at: now, isCancelled: Task.isCancelled
                  ),
                  let request = profile.request(for: record) else { return .finished(.ownershipLost) }
            guard !availabilityBusy else { return .retry }
            var response = checkedResponse(response, request: request, availability: availability)
            guard claim.lifecycle.hasActiveApprovedOwnership, permit.isExecuting,
                  authorizesCurrentClaim(claim, record: record, in: profile.state,
                                         at: clock(), isCancelled: Task.isCancelled) else { return .finished(.ownershipLost) }
            if response.addsEthereumChain {
                switch completeChainAddition(permit) {
                case .completed: break
                case .busy: return .retry
                case .failed(let error):
                    guard let failure = ApprovedCompletion.failure(
                        error, permit: permit
                    )?.response(for: permit) else { return .finished(.ownershipLost) }
                    response = failure
                }
            }
            let completedAt = clock()
            guard let responseData = responses.boundedResponseData(response, request: request),
                  profile.applyAuthorityEffect(response, record: record, now: completedAt, responses: responses) else { return .finished(.ownershipLost) }
            return .finished(publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: completedAt) {
                permit.releaseLease()
            })
        case .broadcastPrepared(let claimID, _, let recoveryResponse, _):
            guard claim.lifecycle.hasActiveApprovedOwnership,
                  claim.matches(handle: record.handle, value: claimID),
                  let request = profile.request(for: record),
                  let responseData = responses.boundedResponseData(
                      response, request: request, recoveryResponseData: recoveryResponse
                  ) else { return .finished(.ownershipLost) }
            if request.provider == .ethereum, claim.lifecycle.checkpointedBroadcast != nil {
                guard let settlement = broadcastSettlement(response, data: responseData, permit: permit) else { return .retry }
                if !persistBroadcastOutcomeLocked(settlement, permit: permit) {
                    profile.complete(at: index, response: responseData, date: clock())
                    return savePendingSettlementLocked(settlement, in: &profile, at: index, permit: permit)
                }
            }
            return .finished(publishCompletionLocked(profile: &profile, index: index, responseData: responseData, completedAt: clock()) {
                permit.releaseLease()
            })
        case .completed(_, let stored, _):
            var noncePersisted = false
            if claim.lifecycle.checkpointedBroadcast != nil, response.provider == .ethereum {
                guard let data = responses.boundedResponseData(response, request: permit.request),
                      let settlement = broadcastSettlement(response, data: data, permit: permit, published: stored) else { return .retry }
                noncePersisted = persistBroadcastOutcomeLocked(settlement, permit: permit)
                if !noncePersisted {
                    guard let terminal = ExtensionRequestProfileCodec.decodeResponseData(stored, id: record.id),
                          settlement.matches(terminal, encoded: stored) else { return .retry }
                    return savePendingSettlementLocked(settlement, in: &profile, at: index, permit: permit)
                }
            }
            guard files.synchronizeProfileLocked(claim.handle.profileIdentifier) else {
                return noncePersisted ? .finished(.retryablePersistenceFailure) : .storageUnavailable(for: permit)
            }
            if permit.releaseLease() { files.removeOperationLockLocked(handle: record.handle) }
            return .finished(.persisted)
        case .pending:
            return .finished(.ownershipLost)
        }
    }

    private func savePendingSettlementLocked(_ settlement: ExtensionRequestStoreFiles.EthereumBroadcastSettlement,
                                             in profile: inout ValidatedProfile, at index: Int,
                                             permit: ExtensionBridge.ApprovedExecutionPermit) -> ApprovedCompletionAttempt {
        if let stored = profile.state.records[index].pendingEthereumSettlement {
            guard stored.settlement == settlement, files.synchronizeProfileLocked(permit.handle.profileIdentifier) else { return .retry }
        } else {
            guard let uptime = try? files.nonceUptime() else { return .retry }
            profile.state.records[index].pendingEthereumSettlement = .init(settlement: settlement, protectedAtUptime: uptime)
            guard writeProfileLocked(profile, failureRecovery: .readBack) else { return .retry }
        }
        if permit.releaseLease() { files.removeOperationLockLocked(handle: permit.handle) }
        return .finished(.persisted)
    }

    private func broadcastSettlement(_ response: ResponseToExtension, data: Data, permit: ExtensionBridge.ApprovedExecutionPermit,
                                     checkpoint: PreparedBroadcast? = nil, published: Data? = nil) -> ExtensionRequestStoreFiles.EthereumBroadcastSettlement? {
        guard let checkpoint = checkpoint ?? permit.claim.lifecycle.checkpointedBroadcast, checkpoint.executionID == permit.executionID,
              case .ethereum(_, let expectedHash, _) = checkpoint.transaction,
              let hash = WalletEncoding.hexData(expectedHash), hash.count == 32 else { return nil }
        let outcome: ExtensionRequestStoreFiles.EthereumBroadcastSettlement.Outcome
        switch response.payload {
        case .result(.string(let result)) where WalletEncoding.hexData(result) == hash: outcome = .accepted
        case .result: return nil
        case .error where response.ethereumSubmissionRuledOut:
            guard let rejection = responses.journalRejectionData(response, responseData: data) else { return nil }
            outcome = .rejected(rejection, fullResponseDigest: rejection == data ? nil : Data(SHA256.hash(data: data)))
        case .error: outcome = .uncertain
        }
        var settlement = ExtensionRequestStoreFiles.EthereumBroadcastSettlement(claimID: permit.claim.lifecycle.value,
            admissionDeadline: permit.request.admissionDeadline, transactionHash: hash, outcome: outcome)
        if let published, let timeout = checkpoint.recoveryCompletion(for: permit)?.response(for: permit),
           responses.exactResponseData(timeout) == published {
            settlement.unknownResponseDigest = Data(SHA256.hash(data: published))
        } else if outcome == .uncertain, published == nil || published == data {
            settlement.unknownResponseDigest = Data(SHA256.hash(data: data))
        }
        return settlement
    }

    @concurrent
    fileprivate func settleLateResult(_ result: ApprovedCompletion, dispatch: ExtensionBridge.BroadcastDispatchPermit) async {
        let permit = dispatch.approvedPermit
        guard case .ethereum = dispatch.broadcast.transaction, let response = result.response(for: permit),
              let data = responses.boundedResponseData(response, request: permit.request),
              let settlement = broadcastSettlement(response, data: data, permit: permit, checkpoint: dispatch.broadcast)
        else { return }
        guard settlement.outcome != .uncertain,
              let timeout = dispatch.broadcast.recoveryCompletion(for: permit)?.response(for: permit),
              let timeoutData = responses.exactResponseData(timeout) else { return }
        let binding = permit.claim.binding
        func settleJournal(_ value: ExtensionRequestStoreFiles.EthereumBroadcastSettlement) -> Bool? {
            try? files.settleVerifiedBroadcastLocked(value, handle: binding.handle, fingerprint: binding.fingerprint)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(ExtensionBridge.executionLifetime))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let finished = files.withExistingStoreLock(unavailable: false, missing: false, withoutProfileDirectory: { _ in settleJournal(settlement) != nil }) {
                guard case .state(var profile) = observeProfileFileLocked(at: files.profileURL(binding.handle.profileIdentifier),
                        profileIdentifier: binding.handle.profileIdentifier),
                      let index = profile.state.records.firstIndex(where: binding.matchesRequest),
                      profile.state.records[index].nonceIssuanceGeneration != nil,
                      case .completed(_, let stored, _) = profile.state.records[index].state
                else { return settleJournal(settlement) != nil }
                var confirmed = settlement
                let prior = profile.state.records[index].pendingEthereumSettlement?.settlement
                let digest = Data(SHA256.hash(data: stored))
                let matchesPrior = prior?.outcome == .uncertain && prior?.unknownResponseDigest == digest &&
                    prior?.claimID == settlement.claimID && prior?.transactionHash == settlement.transactionHash &&
                    prior?.admissionDeadline == settlement.admissionDeadline
                if matchesPrior || stored == timeoutData { confirmed.unknownResponseDigest = digest }
                let journal = settleJournal(confirmed)
                if journal == true { return true }
                if let prior {
                    if prior == confirmed { return files.synchronizeProfileLocked(binding.handle.profileIdentifier) }
                    guard matchesPrior else { return journal != nil }
                } else {
                    guard journal == nil, stored == timeoutData else { return journal != nil }
                }
                guard let uptime = try? files.nonceUptime() else { return false }
                profile.state.records[index].pendingEthereumSettlement = .init(settlement: confirmed, protectedAtUptime: uptime)
                return writeProfileLocked(profile, failureRecovery: .readBack)
            }
            if finished { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func persistBroadcastOutcomeLocked(_ settlement: ExtensionRequestStoreFiles.EthereumBroadcastSettlement,
                                               permit: ExtensionBridge.ApprovedExecutionPermit) -> Bool {
        updateBroadcastNonceLocked(.settle(settlement, fingerprint: permit.claim.binding.fingerprint),
                                   handle: permit.handle, claimID: settlement.claimID)
    }

    private func observeReleasedBroadcastOwnerLocked(_ record: Record) {
        guard case .broadcastPrepared(let claimID, let request, _, _) = record.state, request.provider == .ethereum else { return }
        _ = updateBroadcastNonceLocked(.observeReleasedOwner, handle: record.handle, claimID: claimID)
    }

    private func persistNotSubmittedLocked(transactionHash: String, record: Record) -> Data? {
        guard case .broadcastPrepared(let claimID, let payload, _, _) = record.state else { return nil }
        let response = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: payload.request(for: record)).markingApprovalCommitted()
        guard let data = responses.exactResponseData(response),
              updateBroadcastNonceLocked(.notSubmitted(transactionHash: transactionHash, fingerprint: record.requestFingerprint, response: data),
                                         handle: record.handle, claimID: claimID) else { return nil }
        return data
    }

    private func updateBroadcastNonceLocked(_ operation: ExtensionRequestStoreFiles.EthereumNonceOperation, handle: RequestHandle, claimID: UUID) -> Bool {
        for _ in 0..<2 {
            if (try? files.updateEthereumNonceLocked(operation, handle: handle, claimID: claimID, failureRecovery: .readBack)) == true { return true }
        }
        return false
    }

    private func observeClosedCompletionLocked(
        binding: ExtensionBridge.RequestBinding
    ) -> ExtensionBridge.StoreMutationResult {
        guard case .state(let profile) = observeProfileFileLocked(
            at: files.profileURL(binding.handle.profileIdentifier),
            profileIdentifier: binding.handle.profileIdentifier
        ) else { return .retryablePersistenceFailure }
        guard let index = boundRecordIndex(for: binding, in: profile.state),
              case .completed = profile.state.records[index].state else { return .ownershipLost }
        return synchronizedMutationResultLocked(binding.handle.profileIdentifier)
    }

    private func publishCompletionLocked(
        profile: inout ValidatedProfile,
        index: Int,
        responseData: Data,
        completedAt: Date,
        closeOwnership: () -> Bool
    ) -> ExtensionBridge.StoreMutationResult {
        profile.complete(at: index, response: responseData, date: completedAt)
        guard closeOwnership() else { return .ownershipLost }
        guard writeProfileLocked(profile) else { return .retryablePersistenceFailure }
        files.removeOperationLockLocked(handle: profile.state.records[index].handle)
        return .persisted
    }

    func abandon(permit: ExtensionBridge.ApprovedExecutionPermit, retryExpiredPreflight: Bool = false) -> ExtensionBridge.StoreMutationResult {
        if retryExpiredPreflight {
            return files.withLock(or: .retryablePersistenceFailure) {
                let claim = permit.claim
                guard !permit.preflightIsCurrent, claim.lifecycle.hasActiveApprovedOwnership else { return .ownershipLost }
                guard case .state(var profile) = recoverProfileLocked(handle: claim.handle)
                else { return .retryablePersistenceFailure }
                let now = clock()
                guard let index = boundRecordIndex(for: claim.binding, in: profile.state),
                      now < claim.request.admissionDeadline,
                      profile.state.records[index].nativeDeliveryReceipt == claim.nativeReceipt,
                      authorizesCurrentClaim(claim, record: profile.state.records[index], in: profile.state, at: now, isCancelled: Task.isCancelled)
                else { return .ownershipLost }
                profile.state.records[index].replacementNonce = permit.approval.replacementNonce
                guard profile.state.records[index].returnToReview(), writeProfileLocked(profile, failureRecovery: .readBack)
                else { return .retryablePersistenceFailure }
                permit.releaseLease()
                files.removeOperationLockLocked(handle: claim.handle)
                return .persisted
            }
        }
        guard permit.releaseLease(includingCheckpoint: false) else { return .ownershipLost }
        return recoverAbandoned(permit.claim, pendingNonce: permit.replacementNonceOnAbandon)
    }

    private func recoverAbandoned(
        _ claim: ExtensionBridge.ApprovalClaim,
        pendingNonce: ReplacementNonce?
    ) -> ExtensionBridge.StoreMutationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            guard case .state(let profile) = recoverProfileLocked(handle: claim.handle) else { return .retryablePersistenceFailure }
            guard let record = profile.state.records.first(where: claim.binding.matchesRequest) else { return .ownershipLost }
            switch record.state {
            case .pending:
                guard record.nativeDeliveryReceipt == claim.nativeReceipt,
                      record.replacementNonce == pendingNonce else { return .ownershipLost }
            case .completed:
                break
            case .claimed(let claimID, _, _), .broadcastPrepared(let claimID, _, _, _):
                return claim.matches(handle: record.handle, value: claimID) && claim.binding.matches(record)
                    ? .retryablePersistenceFailure
                    : .ownershipLost
            }
            return synchronizedMutationResultLocked(claim.handle.profileIdentifier)
        }
    }

    func pollResponse(
        handle: RequestHandle, configurationKey: String, maintenance: ResponseMaintenance,
        document: NativeRequestContext.DocumentIdentity
    ) -> ExtensionBridge.ResponseReadResult {
        guard document.isValid, ExtensionRequestProfile.validConfigurationKey(configurationKey) else { return .missing }
        let access = NativeRequestContext.ResponseAccess.document(document)
        var checksJournal = false
        let result: ExtensionBridge.ResponseReadResult = files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            guard !Task.isCancelled else { return .unavailable }
            let identifier = handle.profileIdentifier
            let startedAt = sampleTime()
            let current = readProfileLocked(at: files.profileURL(identifier), profileIdentifier: identifier,
                                            recoverAuthority: maintenance != .none) { decoded in
                guard let decoded, let record = decoded.profile.state.records.first(where: { $0.handle == handle }),
                      record.configurationKey == configurationKey, access.authorizes(record) else { return .missing }
                guard !Task.isCancelled else { return .unavailable }
                checksJournal = record.nonceIssuanceGeneration != nil
                if maintenance == .none, record.state.request != nil { return .state(decoded.profile) }
                if maintenance == .interactive {
                    files.removeOrphanedTemporaryFilesLocked()
                    files.maintainEthereumNoncesLocked()
                }
                return updateDecodedProfileLocked(decoded, profileIdentifier: identifier, startedAt: startedAt,
                                                  operation: .recoverRequests).accessing(handle)
            }
            switch current {
            case .missing: return .missing
            case .corrupt, .unavailable: return .unavailable
            case .state(var profile):
                guard !Task.isCancelled else { return .unavailable }
                if maintenance == .expire,
                   let index = profile.state.records.firstIndex(where: { $0.handle == handle }),
                   !expireApprovalLocked(in: &profile, at: index, now: clock(), elapsed: continuousTime()) {
                    return .unavailable
                }
                let stored = storedResponseLocked(in: profile, handle: handle, configurationKey: configurationKey, access: access)
                return delivery(from: stored, id: handle.id, configurationKey: configurationKey)
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        switch result {
        case .expired: return .missing
        case .missing, .unavailable: break
        case .pending where checksJournal: break
        case .pending, .response, .journalReceipt: return result
        }
        let fallback = recoverMissingEthereumResponse(handle: handle, configurationKey: configurationKey, access: access)
        switch (result, fallback) {
        case (_, .expired): return .missing
        case (.unavailable, .pending), (.unavailable, .missing): return .unavailable
        default: return fallback
        }
    }

    private func expireApprovalLocked(
        in profile: inout ValidatedProfile, at index: Int, now: Date, elapsed: TimeInterval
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

    func prepareResponseDelivery(
        handle: RequestHandle,
        configurationKey: String,
        document: NativeRequestContext.DocumentIdentity
    ) -> ExtensionBridge.ResponseReadResult {
        files.withLock(or: .unavailable) {
            prepareResponseDeliveryLocked(handle: handle, configurationKey: configurationKey, document: document)
        }
    }

    private func recoverResponseProfileLocked(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess,
        manualOnly: Bool = false
    ) -> ProfileRead {
        recoverProfileLocked(profileIdentifier: handle.profileIdentifier, authorize: { snapshot in
            guard let snapshot, let record = snapshot.state.records.first(where: { $0.handle == handle }),
                  record.configurationKey == configurationKey, access.authorizes(record) else { return false }
            return !manualOnly || record.purpose == .manualSwitch
        }).accessing(handle)
    }

    private enum StoredResponse {
        case ready(ProfileState, Record.Purpose, Data)
        case pending, expired, missing, unavailable
    }

    private func storedResponseLocked(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess,
        manualOnly: Bool = false
    ) -> StoredResponse {
        let profile: ValidatedProfile
        switch recoverResponseProfileLocked(handle: handle, configurationKey: configurationKey, access: access, manualOnly: manualOnly) {
        case .state(let current): profile = current
        case .missing: return .missing
        case .corrupt, .unavailable: return .unavailable
        }
        return storedResponseLocked(in: profile, handle: handle, configurationKey: configurationKey, access: access)
    }

    private func storedResponseLocked(
        in profile: ValidatedProfile, handle: RequestHandle, configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> StoredResponse {
        guard let record = profile.state.records.first(where: { $0.handle == handle }),
              record.configurationKey == configurationKey, access.authorizes(record) else { return .missing }
        guard case .completed(_, let stored, _) = record.state else { return .pending }
        if var retention = record.recoveredReceipt {
            guard let expired = try? files.recoveredReceiptExpiredLocked(&retention, record: record, now: clock()) else { return .unavailable }
            if expired { return .missing }
        } else if profile.expiredResponses.contains(handle) {
            // A missing profile reply lets the poller check the journal's longer receipt window.
            return record.nonceIssuanceGeneration == nil ? .expired : .missing
        }
        guard files.synchronizeProfileLocked(handle.profileIdentifier) else { return .unavailable }
        return .ready(profile.state, record.purpose, stored)
    }

    func confirmResponseStatus(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.ResponseStatusResult {
        files.withLock(or: .unavailable) {
            let manualOnly: Bool
            switch access {
            case .document: manualOnly = true
            case .worker, .popup: manualOnly = false
            }
            switch storedResponseLocked(handle: handle, configurationKey: configurationKey, access: access, manualOnly: manualOnly) {
            case .ready(_, let purpose, let stored):
                guard purpose == .networkAddition else { return .ready }
                guard let response = ExtensionRequestProfileCodec.decodeResponseData(stored, id: handle.id) else { return .unavailable }
                return response.addsEthereumChain ? .readyWithNetworkChange : .ready
            case .pending: return .pending
            case .expired, .missing: return .missing
            case .unavailable: return .unavailable
            }
        }
    }

    private func prepareResponseDeliveryLocked(handle: RequestHandle, configurationKey: String,
                                              document: NativeRequestContext.DocumentIdentity) -> ExtensionBridge.ResponseReadResult {
        delivery(from: storedResponseLocked(handle: handle, configurationKey: configurationKey, access: .document(document)),
                 id: handle.id, configurationKey: configurationKey)
    }

    private func delivery(from storedResponse: StoredResponse, id: Int, configurationKey: String) -> ExtensionBridge.ResponseReadResult {
        switch storedResponse {
        case .ready(let profile, _, let stored):
            guard let response = ExtensionRequestProfileCodec.responseJSON(stored, id: id),
                  let delivery = WireProtocol.JSONObject(["id": id, "response": response,
                      "state": ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: configurationKey).json])
            else { return .unavailable }
            return .response(delivery)
        case .pending: return .pending
        case .expired: return .expired
        case .missing: return .missing
        case .unavailable: return .unavailable
        }
    }

    func recoverMissingEthereumResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) -> ExtensionBridge.ResponseReadResult {
        guard case .document(let document) = access, document.isValid,
              ExtensionRequestProfile.validConfigurationKey(configurationKey),
              let digest = try? NativeRequestContext.ResponseOwner.document(document).digest(configurationKey: configurationKey)
        else { return .missing }
        func recoverLocked(_ observed: ProfileRead) -> ExtensionBridge.ResponseReadResult {
            let canRecoverProfile: Bool
            var matching: Record?
            switch observed {
            case .state(let profile):
                if let record = profile.state.records.first(where: { $0.handle == handle }) {
                    guard record.configurationKey == configurationKey, access.authorizes(record) else { return .missing }
                    guard record.nonceIssuanceGeneration != nil else { return .pending }
                    if var retention = record.recoveredReceipt {
                        guard let expired = try? files.recoveredReceiptExpiredLocked(&retention, record: record, now: clock()) else { return .unavailable }
                        if expired { return .expired }
                    }
                    matching = record
                }
                canRecoverProfile = matching == nil
            case .missing: canRecoverProfile = true
            case .corrupt, .unavailable: canRecoverProfile = false
            }
            guard let decision = try? files.ethereumResponseLocked(handle: handle, ownerDigest: digest, matching: matching) else { return .unavailable }
            let receipt: ExtensionRequestStoreFiles.EthereumReceipt
            switch decision {
            case .missing where matching == nil:
                return canRecoverProfile ? .missing : .unavailable
            case .missing, .pending, .deferred, .checkpoint(_, _, .pending):
                return matching?.storedResponseExpired(at: sampleTime()) == true ? .expired : .pending
            case .checkpoint(_, _, .unavailable), .releasedBroadcast: return .unavailable
            case .undispatched(let hash):
                guard let matching, let stored = persistNotSubmittedLocked(transactionHash: hash, record: matching) else { return .unavailable }
                receipt = .stored(stored)
            case .checkpoint(_, let outcome, .ready): receipt = .journal(outcome)
            case .expired: return .expired
            case .terminal(let verified, _):
                if case .stored = verified {
                    let delivery = prepareResponseDeliveryLocked(handle: handle, configurationKey: configurationKey, document: document)
                    if case .response = delivery { return delivery }
                }
                receipt = verified
            }
            guard let data = responses.ethereumReceiptData(receipt, id: handle.id, record: matching),
                  let response = ExtensionRequestProfileCodec.responseJSON(data, id: handle.id) else { return .unavailable }
            if canRecoverProfile, case .state(let profile) = recoverProfileLocked(profileIdentifier: handle.profileIdentifier),
               persistProfileIdentityIfMissing(profile),
               let delivery = WireProtocol.JSONObject(["id": handle.id, "response": response,
                   "state": ExtensionRequestProfile.authoritySnapshot(profile.state, configurationKey: configurationKey).json]) {
                return .response(delivery)
            }
            guard let terminal = WireProtocol.JSONObject(response) else { return .unavailable }
            return .journalReceipt(terminal)
        }
        return files.withExistingStoreLock(unavailable: .unavailable, missing: .missing, withoutProfileDirectory: { status in
            recoverLocked(status == .missing ? .missing : .unavailable)
        }) {
            recoverLocked(observeProfileFileLocked(at: files.profileURL(handle.profileIdentifier), profileIdentifier: handle.profileIdentifier))
        }
    }

    func acknowledgeResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.StoreMutationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            var profile: ValidatedProfile
            switch recoverResponseProfileLocked(handle: handle, configurationKey: configurationKey, access: access) {
            case .state(let current): profile = current
            case .missing: return .ownershipLost
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            guard let index = profile.state.records.firstIndex(where: {
                $0.handle == handle && $0.configurationKey == configurationKey && access.authorizes($0)
            }) else { return .ownershipLost }
            switch profile.state.records[index].acknowledgeResponse() {
            case .notCompleted: return .retryablePersistenceFailure
            case .alreadyRecorded: return synchronizedMutationResultLocked(handle.profileIdentifier)
            case .recorded: break
            }
            return writeProfileLocked(profile, failureRecovery: .readBack)
                ? .persisted
                : .retryablePersistenceFailure
        }
    }

    func releaseResponse(
        handle: RequestHandle,
        configurationKey: String,
        access: NativeRequestContext.ResponseAccess
    ) -> ExtensionBridge.StoreMutationResult {
        guard case .document(let document) = access, document.isValid,
              ExtensionRequestProfile.validConfigurationKey(configurationKey),
              let digest = try? NativeRequestContext.ResponseOwner.document(document).digest(configurationKey: configurationKey)
        else { return .ownershipLost }
        return files.withLock(or: .retryablePersistenceFailure) {
            var profile: ValidatedProfile
            switch observeProfileFileLocked(at: files.profileURL(handle.profileIdentifier), profileIdentifier: handle.profileIdentifier) {
            case .state(let current): profile = current
            case .missing: return .ownershipLost
            case .corrupt, .unavailable: return .retryablePersistenceFailure
            }
            let now = sampleTime()
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                guard profile.state.releasedAttempts.contains(where: {
                    $0.id == handle.id && $0.requestToken == handle.token.value && $0.ownerDigest == digest &&
                        !$0.expired(at: now)
                }) else { return .ownershipLost }
                return synchronizedMutationResultLocked(handle.profileIdentifier)
            }
            let record = profile.state.records[index]
            guard record.configurationKey == configurationKey, access.authorizes(record),
                  record.nonceIssuanceGeneration == nil, record.pendingEthereumSettlement == nil,
                  record.recoveredReceipt == nil, case .completed = record.state,
                  record.purpose == .ordinary || record.purpose == .networkAddition
            else { return .ownershipLost }
            guard files.removeOperationLockLocked(handle: handle) else { return .retryablePersistenceFailure }
            profile.releaseResponse(at: index, ownerDigest: digest, now: now)
            guard writeProfileLocked(profile, failureRecovery: .readBack) else { return .retryablePersistenceFailure }
            return .persisted
        }
    }

    private func beginImmediateCompletion(
        handle: RequestHandle,
        expectedReceipt: ReceiptIdentity?,
        expectedBinding: ExtensionBridge.RequestBinding?,
        resolution: ImmediateResolution
    ) -> ImmediateCompletionStep {
        files.withLock(or: .completed(.retryablePersistenceFailure)) {
            guard !Task.isCancelled else { return .completed(.ownershipLost) }
            guard case .state(var profile) = reconcileProfileAuthorityLocked(handle: handle) else { return .completed(.retryablePersistenceFailure) }
            guard let index = profile.state.records.firstIndex(where: { $0.handle == handle }) else {
                return .completed(.ownershipLost)
            }
            guard case .pending = profile.state.records[index].state,
                  expectedBinding?.matches(profile.state.records[index]) != false,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt,
                    expected: expectedReceipt
                  ) else {
                return .completed(.ownershipLost)
            }
            let request: SafariRequest
            switch profile.transitionExpiredPending(
                at: index,
                now: clock(), continuousTime: continuousTime(), responses: responses
            ) {
            case .active(let activeRequest, _):
                request = activeRequest
            case .expired:
                return .completed(writeProfileLocked(profile)
                    ? .ownershipLost
                    : .retryablePersistenceFailure)
            case .unavailable:
                return .completed(.retryablePersistenceFailure)
            }
            guard ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state) else {
                return .completed(.ownershipLost)
            }
            let completion = ImmediateCompletion(
                store: self,
                binding: .init(record: profile.state.records[index], request: request),
                ownership: .pending(expectedReceipt),
                resolution: resolution
            )
            if completion.requiresNetworkResolution { return .needsResolution(completion) }
            do {
                guard let resolved = try resolvedImmediateCompletion(completion) else { return .completed(.ownershipLost) }
                return .completed(finishPendingLocked(profile: &profile, index: index, response: resolved.response))
            } catch {
                return .completed(Task.isCancelled ? .ownershipLost : .retryablePersistenceFailure)
            }
        }
    }

    private func finish(
        binding: ExtensionBridge.RequestBinding,
        expectedReceipt: ReceiptIdentity?,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease?
    ) -> ExtensionBridge.StoreMutationResult {
        files.withLock(or: .retryablePersistenceFailure) {
            guard !Task.isCancelled else { return .ownershipLost }
            guard case .state(var profile) = reconcileProfileAuthorityLocked(handle: binding.handle) else { return .retryablePersistenceFailure }
            guard let index = boundRecordIndex(for: binding, in: profile.state),
                  case .pending = profile.state.records[index].state,
                  ExtensionRequestProfile.receiptMatches(
                    profile.state.records[index].nativeDeliveryReceipt, expected: expectedReceipt
                  ) else { return .ownershipLost }
            return finishPendingLocked(profile: &profile, index: index, response: response, availability: availability)
        }
    }

    private func finishPendingLocked(
        profile: inout ValidatedProfile,
        index: Int,
        response: ResponseToExtension,
        availability: WalletAccountAvailabilityLease? = nil
    ) -> ExtensionBridge.StoreMutationResult {
        guard !Task.isCancelled else { return .ownershipLost }
        guard let request = profile.request(for: profile.state.records[index]) else { return .retryablePersistenceFailure }
        let response = checkedResponse(response, request: request, availability: availability)
        let responseData = responses.boundedResponseData(response, request: request)
        let now = clock()
        switch profile.transitionExpiredPending(at: index, now: now, continuousTime: continuousTime(), responses: responses) {
        case .active: break
        case .expired:
            return writeProfileLocked(profile) ? .ownershipLost : .retryablePersistenceFailure
        case .unavailable: return .retryablePersistenceFailure
        }
        guard let responseData else { return .retryablePersistenceFailure }
        guard !Task.isCancelled,
              ExtensionRequestProfile.authorityIsCurrent(profile.state.records[index], in: profile.state),
              profile.applyAuthorityEffect(response, record: profile.state.records[index], now: now, responses: responses) else { return .ownershipLost }
        profile.complete(at: index, response: responseData, date: now)
        return writeProfileLocked(profile, failureRecovery: .readBack)
            ? .persisted
            : .retryablePersistenceFailure
    }

    private func accountsRequiringAvailability(
        for response: ResponseToExtension,
        request: SafariRequest
    ) -> Set<WalletAccountDescriptor>? {
        switch response.mutation {
        case .accounts:
            return Set(response.approvedAccounts)
        case .ethereumChain(let chainID):
            guard case .ethereum(let body) = request.body,
                  body.method == .switchEthereumChain,
                  chainID != request.authorizedEthereumChainId else { return [] }
            guard let account = request.authorizedAccount else { return body.address.isEmpty ? [] : nil }
            guard account.coin == .ethereum,
                  body.address.isEmpty || account.normalizedAddress == WalletCoin.ethereum.normalizedAddress(body.address) else { return nil }
            return [account]
        case .revokeSolana, .none:
            return []
        }
    }

    private func acquireAvailability(
        for response: ResponseToExtension,
        request: SafariRequest
    ) throws(WalletAccountAvailability.AcquisitionError) -> WalletAccountAvailabilityLease? {
        guard let accounts = accountsRequiringAvailability(for: response, request: request),
              !accounts.isEmpty else { return nil }
        return try accountAvailability(accounts)
    }

    private func prepareAvailability(
        for response: ResponseToExtension,
        request: SafariRequest,
        network: EthereumNetwork? = nil
    ) -> CompletionAvailability {
        guard !Task.isCancelled else { return CompletionAvailability(lease: nil, isBusy: false) }
        do {
            let lease = try acquireAvailability(for: response, request: request)
            guard !Task.isCancelled else {
                lease?.release()
                return CompletionAvailability(lease: nil, isBusy: false)
            }
            guard let network, let lease else { return CompletionAvailability(lease: lease, isBusy: false) }
            guard let route = try networkAvailability(network) else {
                lease.release()
                return CompletionAvailability(lease: nil, isBusy: false)
            }
            return CompletionAvailability(lease: .init(validate: { lease.isValid && route.isValid },
                release: { route.release(); lease.release() }), isBusy: false)
        } catch {
            return CompletionAvailability(lease: nil, isBusy: !Task.isCancelled)
        }
    }

    private func checkedResponse(
        _ response: ResponseToExtension,
        request: SafariRequest,
        availability: WalletAccountAvailabilityLease?
    ) -> ResponseToExtension {
        guard let accounts = accountsRequiringAvailability(for: response, request: request),
              accounts.isEmpty || availability?.isValid == true else {
            return ResponseToExtension(for: request, error: .init(messageKey: .failedToLoad))
        }
        return response
    }

    private func sampleTime() -> ExtensionRequestProfile.ClockSample {
        .init(continuous: continuousTime(), wall: clock())
    }

    private enum ProfileUpdateOperation: Equatable {
        case reconcileAuthority
        case recoverRequests
    }

    private func observeProfile(profileIdentifier: UUID?) -> ProfileRead {
        files.withExistingStoreLock(unavailable: .unavailable, missing: .missing) {
            observeProfileFileLocked(
                at: files.profileURL(profileIdentifier),
                profileIdentifier: profileIdentifier
            )
        }
    }

    private func observeProfileFileLocked(
        at url: URL,
        profileIdentifier: UUID?,
        recoverAuthority: Bool = false
    ) -> ProfileRead {
        readProfileLocked(at: url, profileIdentifier: profileIdentifier, recoverAuthority: recoverAuthority) { decoded in
            guard let decoded else { return .missing }
            return .state(decoded.profile)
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

    private func reconcileProfileAuthorityLocked(
        handle: RequestHandle,
        interrupting: (Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        return updateProfileFileLocked(
            at: files.profileURL(handle.profileIdentifier),
            profileIdentifier: handle.profileIdentifier,
            startedAt: sampleTime(),
            operation: .reconcileAuthority,
            interrupting: interrupting
        ).accessing(handle)
    }

    private func recoverProfileLocked(handle: RequestHandle, startedAt: ExtensionRequestProfile.ClockSample? = nil) -> ProfileRead {
        recoverProfileLocked(profileIdentifier: handle.profileIdentifier, startedAt: startedAt).accessing(handle)
    }

    private func recoverProfileLocked(
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample? = nil,
        authorize: (ValidatedProfile?) -> Bool = { _ in true }
    ) -> ProfileRead {
        let start = startedAt ?? sampleTime()
        return updateProfileFileLocked(
            at: files.profileURL(profileIdentifier), profileIdentifier: profileIdentifier,
            startedAt: start, operation: .recoverRequests, authorize: authorize
        )
    }

    private func restoreEthereumBroadcastsLocked(
        in profile: inout ValidatedProfile,
        startedAt: ExtensionRequestProfile.ClockSample,
        ownerReleased: (RequestHandle) -> Bool,
        recordOwnerRelease: (RequestHandle, Bool) -> Void,
        interrupting: (Record) -> Bool,
        locksToRemove: inout [RequestHandle]
    ) -> Bool? {
        let now = startedAt.wall
        let candidates = profile.state.records.indices.filter { index in
            let record = profile.state.records[index]
            guard let payload = record.state.request, case .ethereum(let body) = payload.body, body.method == .signTransaction else { return false }
            if case .broadcastPrepared = record.state {
                return ownerReleased(record.handle) || interrupting(record) || !files.nonceOwnerNamesMatchLocked(record.handle)
            }
            return true
        }
        guard !candidates.isEmpty else { return false }
        guard var snapshot = files.recoveryNonceIndexLocked(at: now) else {
            profile.deferredEthereumRequests = Set(candidates.map { profile.state.records[$0].handle })
            profile.ethereumRequestsWithoutEvidence = profile.deferredEthereumRequests
            return false
        }
        var changed = false
        for index in candidates.reversed() {
            let record = profile.state.records[index]
            func decision() -> ExtensionRequestStoreFiles.EthereumRecovery {
                do {
                    return try files.ethereumRecoveryLocked(handle: record.handle, record: record, snapshot: snapshot, now: now,
                        interrupting: interrupting(record), observeOwner: { recordOwnerRelease(record.handle, $0) })
                } catch {
                    return .deferred(withoutEvidence: snapshot.reservation(for: record.handle) == nil &&
                        snapshot.reservation(for: record.enqueueAttempt, in: record.profileIdentifier) == nil)
                }
            }
            var recovery = decision()
            switch recovery {
            case .undispatched, .releasedBroadcast:
                guard let original = snapshot.reservation(for: record.handle) else { return nil }
                if case .undispatched(let hash) = recovery {
                    guard persistNotSubmittedLocked(transactionHash: hash, record: record) != nil else {
                        profile.deferredEthereumRequests.insert(record.handle)
                        continue
                    }
                } else {
                    _ = updateBroadcastNonceLocked(.observeReleasedOwner, handle: record.handle, claimID: original.claimID)
                }
                guard let refreshed = files.recoveryNonceIndexLocked(at: now),
                      let settled = refreshed.reservation(for: record.handle), settled.claimID == original.claimID,
                      settled.receiptRetention != nil else {
                    profile.deferredEthereumRequests.insert(record.handle)
                    continue
                }
                snapshot = refreshed
                recovery = decision()
            default: break
            }
            if case .expired(let receipt, let retention) = recovery,
               ownerReleased(record.handle), !ExtensionRequestProfile.canRetireAdmissionRecord(record, now: startedAt) {
                recovery = .terminal(receipt, retention: retention)
            }
            switch recovery {
            case .missing, .pending: continue
            case .deferred(let withoutEvidence):
                profile.deferredEthereumRequests.insert(record.handle)
                if withoutEvidence { profile.ethereumRequestsWithoutEvidence.insert(record.handle) }
            case .checkpoint(let claimID, let outcome, _):
                if case .broadcastPrepared = record.state { continue }
                guard let request = record.state.request, let data = responses.ethereumJournalResponse(outcome, id: record.id) else { return nil }
                profile.state.records[index].state = .broadcastPrepared(claimID: claimID, request: request,
                    recoveryResponse: data, approval: record.claimedApproval?.broadcast ?? .ordinary)
                changed = true
            case .expired:
                guard ownerReleased(record.handle) else {
                    profile.deferredEthereumRequests.insert(record.handle)
                    continue
                }
                profile.state.records.remove(at: index)
                locksToRemove.append(record.handle)
                changed = true
            case .terminal(let receipt, let retention):
                guard let data = responses.ethereumReceiptData(receipt, id: record.id, record: record) else { return nil }
                profile.complete(at: index, response: data, date: now, retention: retention)
                locksToRemove.append(record.handle)
                changed = true
            case .undispatched, .releasedBroadcast:
                profile.deferredEthereumRequests.insert(record.handle)
            }
        }
        return changed
    }

    private func updateProfileFileLocked(
        at url: URL,
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        authorize: (ValidatedProfile?) -> Bool = { _ in true },
        interrupting: (Record) -> Bool = { _ in false }
    ) -> ProfileRead {
        readProfileLocked(at: url, profileIdentifier: profileIdentifier, recoverAuthority: operation == .recoverRequests) { decoded in
            guard authorize(decoded?.profile) else { return .missing }
            return updateDecodedProfileLocked(decoded, profileIdentifier: profileIdentifier, startedAt: startedAt,
                                              operation: operation, interrupting: interrupting)
        }
    }

    private func updateDecodedProfileLocked(
        _ decoded: ExtensionRequestProfileCodec.DecodedProfile?,
        profileIdentifier: UUID?,
        startedAt: ExtensionRequestProfile.ClockSample,
        operation: ProfileUpdateOperation,
        interrupting: (Record) -> Bool = { _ in false }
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
        interrupting: (Record) -> Bool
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
        guard let restored = restoreEthereumBroadcastsLocked(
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
            if files.clearPublishedSettlementsLocked(in: &profile) { changed = true }
            let abandonedHandles = Set(profile.state.records.compactMap { record -> RequestHandle? in
                guard !profile.deferredEthereumRequests.contains(record.handle) else { return nil }
                switch record.state {
                case .claimed, .broadcastPrepared:
                    guard ownerReleased(record.handle) else { return nil }
                    observeReleasedBroadcastOwnerLocked(record)
                    return record.handle
                case .pending, .completed:
                    return nil
                }
            })
            guard let maintenance = profile.maintain(startedAt: startedAt, checkedAt: sampleTime(),
                                                    recoveredReceiptExpired: files.recoveredReceiptExpiredLocked,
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
            files.maintainEthereumNoncesLocked()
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
            files.maintainEthereumNoncesLocked()
            _ = updateProfileFileLocked(
                at: files.profileURL(profileIdentifier),
                profileIdentifier: profileIdentifier,
                startedAt: sampleTime(), operation: .recoverRequests
            )
            return true
        }
    }

    private func uniqueToken(
        in profile: ProfileState,
        excluding excluded: UUID? = nil
    ) -> UUID? {
        for _ in 0..<16 {
            let candidate = token()
            if candidate != excluded,
               !profile.releasedAttempts.contains(where: { $0.requestToken == candidate }),
               !profile.records.contains(where: {
                   $0.requestToken == candidate ||
                    $0.nativeDeliveryNonce.value == candidate
               }) {
                return candidate
            }
        }
        return nil
    }

    private func nextID(excluding value: UUID) -> UUID? {
        for _ in 0..<16 {
            let candidate = token()
            if candidate != value { return candidate }
        }
        return nil
    }

    private func writeProfileLocked(
        _ profile: ValidatedProfile,
        failureRecovery: WriteFailureRecovery = .none
    ) -> Bool {
        guard let data = ExtensionRequestProfileCodec.profileData(profile) else { return false }
        return publishProfileLocked(
            data, profileIdentifier: profile.state.profileIdentifier,
            failureRecovery: failureRecovery
        )
    }

    private func publishProfileLocked(
        _ data: Data,
        profileIdentifier: UUID?,
        failureRecovery: WriteFailureRecovery
    ) -> Bool {
        defer { codec.withLock { $0.invalidate() } }
        return files.publishProfileDataLocked(data, profileIdentifier: profileIdentifier, failureRecovery: failureRecovery)
    }

    private func synchronizedMutationResultLocked(
        _ profileIdentifier: UUID?
    ) -> ExtensionBridge.StoreMutationResult {
        files.synchronizeProfileLocked(profileIdentifier)
            ? .persisted
            : .retryablePersistenceFailure
    }

    private func emptyProfile(
        _ profileIdentifier: UUID?,
        revocationCursor: WalletAuthorityRevocationLedger.Cursor
    ) -> ValidatedProfile {
        ValidatedProfile(
            state: ProfileState(
                profileIdentifier: profileIdentifier,
                authorityEpoch: token(),
                revocationCursor: revocationCursor
            )
        )
    }

    private func snapshot(
        _ record: Record,
        request: SafariRequest?,
        sequence: Int,
        isManualSwitch: Bool
    ) -> ExtensionBridge.Snapshot? {
        let state: ExtensionBridge.Snapshot.State
        var activeClaimID: UUID?
        var pendingDeadline: ContinuousClock.Instant?
        var pendingWallDeadline: Date?
        if record.state.isUncommitted {
            let instant = monotonicClock()
            pendingDeadline = instant + .seconds(record.remainingApprovalLifetime(at: continuousTime()))
            pendingWallDeadline = record.approvalCutoff
        }
        switch record.state {
        case .pending(_, let approval):
            guard let request else { return nil }
            let queuedApproval: ExtensionBridge.Snapshot.QueuedApproval
            switch approval {
            case .unowned:
                queuedApproval = .unowned
            case .delivered(let receipt):
                queuedApproval = .delivered(receipt)
            }
            state = .queued(request: request, approval: queuedApproval)
        case .claimed, .broadcastPrepared:
            guard let request else { return nil }
            if case .claimed(let id, _, _) = record.state { activeClaimID = id }
            state = .approving(
                request: request,
                nativeApproval: record.nativeApproval.map {
                    .init(receipt: $0.receipt, approvedAt: $0.approvedAt,
                          executionContext: record.nativeExecutionContext)
                }
            )
        case .completed:
            state = .responded
        }
        return ExtensionBridge.Snapshot(
            handle: record.handle,
            state: state,
            nativeDeliveryNonce: record.nativeDeliveryNonce,
            host: record.host,
            configurationKey: record.configurationKey,
            revisions: record.revisions,
            createdAt: record.createdAt,
            enqueueAttempt: record.enqueueAttempt,
            sequence: sequence,
            requestBinding: request.map { .init(record: record, request: $0) },
            activeClaimID: activeClaimID,
            pendingDeadline: pendingDeadline,
            pendingWallDeadline: pendingWallDeadline,
            isManualSwitch: isManualSwitch
        )
    }

}

extension ExtensionBridge {
    struct RequestBinding: Equatable, Sendable {
        let handle: RequestHandle
        let request: SafariRequest
        let replacementNonce: ReplacementNonce?
        fileprivate let fingerprint: Data
        fileprivate let authority: RequestAuthorityVersion

        fileprivate init(record: ExtensionRequestProfile.Record, request: SafariRequest) {
            handle = record.handle
            self.request = request
            replacementNonce = record.boundReplacementNonce
            fingerprint = record.requestFingerprint
            authority = record.authority
        }

        fileprivate func matchesRequest(_ record: ExtensionRequestProfile.Record) -> Bool {
            handle == record.handle && fingerprint == record.requestFingerprint && authority == record.authority
        }

        fileprivate func matches(_ record: ExtensionRequestProfile.Record) -> Bool {
            matchesRequest(record) && (!record.state.isActive || replacementNonce == record.boundReplacementNonce)
        }

        func matchesRequestAndAuthority(_ other: Self) -> Bool {
            handle == other.handle && fingerprint == other.fingerprint && authority == other.authority
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.matchesRequestAndAuthority(rhs) && lhs.replacementNonce == rhs.replacementNonce
        }
    }

    fileprivate final class ExecutionLifecycle: Sendable {
        private enum AuthorizationStage { case before, after }
        private enum DispatchSlot { case ready, consumed }
        private enum Phase {
            case claimed, preparing, authorized, executing
            case checkpointed(PreparedBroadcast, DispatchSlot, BroadcastDispatchPermit.Lease)
            case closed(AuthorizationStage)
        }
        private enum SigningSlot {
            case unissued, ready, signing, used, finished
        }

        let binding: RequestBinding
        let authority: ExecutionAuthority
        let deadline: ClaimDeadline
        let value: UUID
        let nativeReceipt: NativeDeliveryReceipt?
        let nativeConsent: ReviewConsent?
        let executionID = UUID()
        let signingDeadline: Date
        let replacementNonceOnAbandon: ReplacementNonce?
        private let lease: OperationLease
        var heldFileMetadata: FileDescriptorMetadata? { lease.heldFileMetadata }
        private struct State {
            var phase = Phase.claimed
            var signing = SigningSlot.unissued
        }
        private let state = Mutex(State())

        init(
            record: ExtensionRequestProfile.Record,
            request: SafariRequest,
            value: UUID,
            lease: OperationLease,
            authority: ExecutionAuthority,
            deadline: ClaimDeadline,
            nativeConsent: ReviewConsent?
        ) {
            binding = .init(record: record, request: request)
            replacementNonceOnAbandon = record.replacementNonce
            self.authority = authority
            self.deadline = deadline
            self.nativeConsent = nativeConsent
            self.value = value
            self.lease = lease
            nativeReceipt = record.nativeDeliveryReceipt
            signingDeadline = authority.signingDeadline(for: request)
        }

        var isPreparing: Bool {
            state.withLock { state in
                if case .preparing = state.phase { return true }
                return false
            }
        }

        var wasNeverAuthorized: Bool {
            state.withLock { state in
                switch state.phase {
                case .claimed, .preparing, .closed(.before): true
                case .authorized, .executing, .checkpointed, .closed(.after): false
                }
            }
        }

        var canCompleteUnapproved: Bool {
            state.withLock { state in
                switch state.phase {
                case .preparing, .closed(.before): true
                case .claimed, .authorized, .executing, .checkpointed, .closed(.after): false
                }
            }
        }

        var hasActiveApprovedOwnership: Bool {
            state.withLock { state in
                switch state.phase {
                case .authorized, .executing, .checkpointed: true
                case .claimed, .preparing, .closed: false
                }
            }
        }

        var checkpointedBroadcast: PreparedBroadcast? {
            state.withLock { state in
                guard case .checkpointed(let broadcast, _, _) = state.phase else { return nil }
                return broadcast
            }
        }

        var isClosed: Bool {
            state.withLock { state in
                if case .closed = state.phase { return true }
                return false
            }
        }

        func adoptForExecution() -> Bool {
            state.withLock { state in
                guard case .claimed = state.phase else { return false }
                state.phase = .preparing
                return true
            }
        }

        func authorize(_ approval: ResolvedDappApproval, preflightIsCurrent: () -> Bool) -> Bool {
            state.withLock { state in
                guard case .preparing = state.phase, preflightIsCurrent(), approval.consumeAuthorization() else { return false }
                state.phase = .authorized
                return true
            }
        }

        func consumeExecution(now: Date) -> Bool {
            state.withLock { state in
                guard case .authorized = state.phase, executionTimeIsCurrent(now) else { return false }
                state.phase = .executing
                return true
            }
        }

        func isExecuting(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase else { return false }
                return executionTimeIsCurrent(now)
            }
        }

        func canRetryCompletion(now: Date) -> Bool {
            state.withLock { state in
                switch state.phase {
                case .executing: executionTimeIsCurrent(now)
                case .checkpointed, .closed(.after): true
                case .claimed, .preparing, .authorized, .closed(.before): false
                }
            }
        }

        private func executionTimeIsCurrent(_ now: Date) -> Bool {
            !deadline.hasElapsed && authority.isWithinExecutionWindow(at: now)
        }

        private func signingTimeIsCurrent(_ now: Date) -> Bool {
            now < signingDeadline && executionTimeIsCurrent(now)
        }

        func issueSigningOperation(now: Date) -> Bool {
            state.withLock { state in
                guard signingTimeIsCurrent(now), case .unissued = state.signing else { return false }
                switch state.phase {
                case .authorized, .executing:
                    state.signing = .ready
                    return true
                case .claimed, .preparing, .checkpointed, .closed:
                    return false
                }
            }
        }

        func beginSigningAttempt(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now),
                      case .ready = state.signing else { return false }
                state.signing = .signing
                return true
            }
        }

        func consumeSigningUse(now: Date, preflightIsCurrent: () -> Bool) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now), preflightIsCurrent(),
                      case .signing = state.signing else { return false }
                state.signing = .used
                return true
            }
        }

        func finishSigningAttempt() {
            state.withLock { state in
                switch state.signing {
                case .ready, .signing, .used:
                    state.signing = .finished
                case .unissued, .finished:
                    break
                }
            }
        }

        func isSigningAttemptCurrent(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase, signingTimeIsCurrent(now) else { return false }
                switch state.signing {
                case .signing, .used: return true
                case .unissued, .ready, .finished: return false
                }
            }
        }

        func isSigningAuthorized(now: Date) -> Bool {
            state.withLock { state in
                guard case .executing = state.phase else { return false }
                return signingTimeIsCurrent(now)
            }
        }

        func checkpoint(broadcast: PreparedBroadcast, nonceLock: FileHandle?) -> Bool {
            state.withLock { state in
                switch state.phase {
                case .executing:
                    state.phase = .checkpointed(broadcast, .ready, .init(nonceLock: nonceLock))
                    return true
                case .checkpointed(let checkpointed, _, _):
                    return checkpointed.hasSameIdentity(as: broadcast)
                case .claimed, .preparing, .authorized, .closed:
                    return false
                }
            }
        }

        func consumeDispatch(broadcast: PreparedBroadcast) -> BroadcastDispatchPermit.Lease? {
            state.withLock { state in
                guard case .checkpointed(let checkpointed, .ready, let lease) = state.phase,
                      checkpointed.hasSameIdentity(as: broadcast) else { return nil }
                state.phase = .checkpointed(checkpointed, .consumed, lease)
                return lease
            }
        }

        @discardableResult
        func closeUnapproved() -> Bool {
            let closed = state.withLock { state in
                switch state.phase {
                case .claimed, .preparing:
                    state.phase = .closed(.before)
                    return true
                case .authorized, .executing, .checkpointed, .closed:
                    return false
                }
            }
            if closed { lease.release() }
            return closed
        }

        @discardableResult
        func closeApproved(includingCheckpoint: Bool = true) -> Bool {
            let closed = state.withLock { state in
                switch state.phase {
                case .authorized, .executing:
                    state.phase = .closed(.after)
                    return true
                case .checkpointed where includingCheckpoint:
                    state.phase = .closed(.after)
                    return true
                case .claimed, .preparing, .checkpointed, .closed:
                    return false
                }
            }
            if closed { lease.release() }
            return closed
        }

        deinit { lease.release() }
    }

    struct ApprovalClaim: Equatable, Sendable {
        fileprivate let lifecycle: ExecutionLifecycle
        var claimID: UUID { lifecycle.value }

        var binding: RequestBinding { lifecycle.binding }
        var replacementNonceOnAbandon: ReplacementNonce? { lifecycle.replacementNonceOnAbandon }
        var replacementNonceAfterAuthenticationCancellation: ReplacementNonce? {
            binding.replacementNonce?.popupDraft == nil ? binding.replacementNonce : nil
        }
        var handle: RequestHandle { binding.handle }
        var request: SafariRequest { binding.request }
        var authority: ExecutionAuthority { lifecycle.authority }
        var deadline: ClaimDeadline { lifecycle.deadline }
        var executionDeadline: Date { deadline.wall }
        fileprivate var nativeReceipt: NativeDeliveryReceipt? { lifecycle.nativeReceipt }

        fileprivate init(
            record: ExtensionRequestProfile.Record,
            request: SafariRequest,
            value: UUID,
            lease: OperationLease,
            authority: ExecutionAuthority,
            deadline: ClaimDeadline,
            nativeConsent: ReviewConsent? = nil
        ) {
            lifecycle = ExecutionLifecycle(
                record: record, request: request, value: value, lease: lease, authority: authority,
                deadline: deadline, nativeConsent: nativeConsent
            )
        }

        func allowsExecution(at now: Date, isCancelled: Bool) -> Bool {
            !deadline.hasElapsed && authority.allowsExecution(at: now, isCancelled: isCancelled)
        }

        fileprivate func matches(handle: RequestHandle, value: UUID) -> Bool {
            self.handle == handle && lifecycle.value == value
        }

        func matchesConsent(_ consent: ReviewConsent) -> Bool {
            guard binding == consent.binding, nativeReceipt == consent.nativeReceipt else { return false }
            if case .native(let approvedAt, _) = authority {
                return approvedAt == consent.approvedAt &&
                    lifecycle.nativeConsent?.sharesAuthorization(with: consent) == true
            }
            return true
        }

        func adoptForExecution() -> Bool { lifecycle.adoptForExecution() }
        func releaseUnapproved() { lifecycle.closeUnapproved() }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.lifecycle === rhs.lifecycle }
    }

    final class ApprovedExecutionPermit: Equatable, Sendable {
        fileprivate let claim: ApprovalClaim
        fileprivate let replacementNonceOnAbandon: ReplacementNonce?
        let approval: ResolvedDappApproval
        fileprivate let authorityStore: ExtensionRequestFileStore
        private let clock: @Sendable () -> Date

        var executionID: UUID { claim.lifecycle.executionID }
        var signingDeadline: Date { claim.lifecycle.signingDeadline }
        var handle: RequestHandle { claim.handle }
        var request: SafariRequest { claim.request }
        var authority: ExecutionAuthority { claim.authority }
        var executionDeadline: Date { claim.executionDeadline }

        fileprivate init(
            claim: ApprovalClaim,
            approval: ResolvedDappApproval,
            clock: @escaping @Sendable () -> Date,
            authorityStore: ExtensionRequestFileStore,
            replacementNonceOnAbandon: ReplacementNonce?
        ) {
            self.claim = claim
            self.replacementNonceOnAbandon = replacementNonceOnAbandon
            self.approval = approval
            self.clock = clock
            self.authorityStore = authorityStore
        }

        // The callback runs under the authority file lock and must not reenter the bridge or mutate wallet source.
        func withCurrentAuthority<Result>(_ operation: () throws -> Result) rethrows -> Result? {
            try authorityStore.withCurrentAuthority(permit: self, operation)
        }

        func consumeExecution() -> Bool { claim.lifecycle.consumeExecution(now: clock()) }
        var isExecuting: Bool { claim.lifecycle.isExecuting(now: clock()) }
        var preflightIsCurrent: Bool { authorityStore.preflightIsCurrent(approval) }
        func allowsExecution(at now: Date, isCancelled: Bool) -> Bool {
            claim.allowsExecution(at: now, isCancelled: isCancelled)
        }
        var canRetryCompletion: Bool { claim.lifecycle.canRetryCompletion(now: clock()) }
        @discardableResult
        func releaseLease(includingCheckpoint: Bool = true) -> Bool {
            guard claim.lifecycle.closeApproved(includingCheckpoint: includingCheckpoint) else { return false }
            AuthorityExecutionHooks.emit(.init(.executionReleased, context: .init(permit: self)))
            return true
        }
        func issueSigningOperation() -> Bool { preflightIsCurrent && claim.lifecycle.issueSigningOperation(now: clock()) }
        func beginSigningAttempt() -> Bool { preflightIsCurrent && claim.lifecycle.beginSigningAttempt(now: clock()) }
        func consumeSigningUse() -> Bool { claim.lifecycle.consumeSigningUse(now: clock(), preflightIsCurrent: { self.preflightIsCurrent }) }
        func finishSigningAttempt() { claim.lifecycle.finishSigningAttempt() }
        var isSigningAttemptCurrent: Bool { claim.lifecycle.isSigningAttemptCurrent(now: clock()) }
        var isSigningAuthorized: Bool { claim.lifecycle.isSigningAuthorized(now: clock()) }

        fileprivate func checkpoint(broadcast: PreparedBroadcast, nonceLock: FileHandle?) -> BroadcastDispatchPermit? {
            guard claim.lifecycle.checkpoint(broadcast: broadcast, nonceLock: nonceLock) else { return nil }
            return BroadcastDispatchPermit(broadcast: broadcast, approvedPermit: self)
        }

        deinit { releaseLease() }

        static func == (lhs: ApprovedExecutionPermit, rhs: ApprovedExecutionPermit) -> Bool { lhs === rhs }
    }

    final class BroadcastDispatchPermit: Equatable, Sendable {
        struct Lease: Sendable {
            fileprivate let nonceLock: FileHandle?
        }

        let broadcast: PreparedBroadcast
        let approvedPermit: ApprovedExecutionPermit

        fileprivate init(broadcast: PreparedBroadcast, approvedPermit: ApprovedExecutionPermit) {
            self.broadcast = broadcast
            self.approvedPermit = approvedPermit
        }

        func consume() -> Lease? {
            approvedPermit.claim.lifecycle.consumeDispatch(broadcast: broadcast)
        }

        func settleLateResult(_ result: ApprovedCompletion) async {
            await approvedPermit.authorityStore.settleLateResult(result, dispatch: self)
        }

        static func == (lhs: BroadcastDispatchPermit, rhs: BroadcastDispatchPermit) -> Bool {
            lhs.approvedPermit == rhs.approvedPermit && lhs.broadcast.hasSameIdentity(as: rhs.broadcast)
        }
    }
}

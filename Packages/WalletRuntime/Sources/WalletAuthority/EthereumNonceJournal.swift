import CryptoKit
import Foundation
import WalletDomain
import WalletStorageSupport

final class EthereumNonceJournal: Sendable {
    let files: ExtensionRequestStoreFiles
    let responses: ExtensionResponseEncoder
    let clock: @Sendable () -> Date
    private let systemUptime: @Sendable () -> TimeInterval

    init(files: ExtensionRequestStoreFiles, dependencies: ExtensionRequestFileStore.Dependencies) {
        self.files = files
        responses = ExtensionResponseEncoder(messages: dependencies.messages)
        clock = dependencies.clock
        systemUptime = dependencies.systemUptime
    }

    enum Admission {
        case available(issuanceEpoch: UUID, generation: UInt64, recoveryEpoch: UUID)
        case rejected, submissionRejected, submissionUnknown, unavailable
    }

    func admissionLocked(at now: Date, attempt: String, profileIdentifier: UUID?, fingerprint: Data,
                         ownerDigest: Data) -> Admission {
        guard let snapshot = recoveryIndexLocked(at: now) else { return .unavailable }
        if let reservation = snapshot.reservation(for: attempt, in: profileIdentifier) {
            guard reservation.requestFingerprint == fingerprint else { return .rejected }
            if reservation.reachedCheckpoint {
                guard ownerDigest == reservation.responseOwnerDigest else { return .rejected }
                if case .rejected = reservation.outcome { return .submissionRejected }
                return .submissionUnknown
            }
            guard let identity = reservation.activeLock,
                  files.nonceOwnerStatusLocked(handle: reservation.owner, identity: identity) == .unlocked else { return .unavailable }
        }
        return .available(issuanceEpoch: snapshot.issuanceEpoch, generation: snapshot.issuanceGeneration,
                          recoveryEpoch: snapshot.recoveryEpoch)
    }

    func reserveLocked(key: Key, automatic: Bool, record: ExtensionRequestProfile.Record,
                       admissionDeadline: Date, claimID: UUID, held: FileDescriptorMetadata) throws -> Bool {
        let reservation = Operation.reserve(
            key: key, automatic: automatic, attempt: record.enqueueAttempt, fingerprint: record.requestFingerprint,
            responseOwnerDigest: record.responseOwnerDigest, admissionDeadline: admissionDeadline,
            authority: record.authority, lockFile: .init(held))
        return try updateLocked(for: (reservation, record.handle, claimID), failureRecovery: .none)
    }

    func checkpointLocked(transactionHash: String, handle: RequestHandle, claimID: UUID) throws {
        _ = try updateLocked(for: (.checkpoint(transactionHash: transactionHash), handle, claimID), failureRecovery: .none)
    }

    func settleLocked(_ settlement: Settlement, handle: RequestHandle, fingerprint: Data) -> Bool {
        updateBroadcastLocked(.settle(settlement, fingerprint: fingerprint), handle: handle, claimID: settlement.claimID)
    }

    func recordPublishedUnknownLocked(hash: String, data: Data, record: ExtensionRequestProfile.Record, claimID: UUID) {
        _ = updateBroadcastLocked(.publishedUnknown(hash: hash, digest: Data(SHA256.hash(data: data)),
            fingerprint: record.requestFingerprint), handle: record.handle, claimID: claimID)
    }

    func observeReleasedOwnerLocked(_ record: ExtensionRequestProfile.Record) {
        guard case .broadcastPrepared(let claimID, let request, _, _) = record.state, request.provider == .ethereum else { return }
        observeReleasedOwnerLocked(handle: record.handle, claimID: claimID)
    }

    func observeReleasedOwnerLocked(handle: RequestHandle, claimID: UUID) {
        _ = updateBroadcastLocked(.observeReleasedOwner, handle: handle, claimID: claimID)
    }

    func persistNotSubmittedLocked(transactionHash: String, record: ExtensionRequestProfile.Record) -> Data? {
        guard case .broadcastPrepared(let claimID, let payload, _, _) = record.state else { return nil }
        let response = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: payload.request(for: record)).markingApprovalCommitted()
        guard let data = responses.exactResponseData(response),
              updateBroadcastLocked(.notSubmitted(transactionHash: transactionHash, fingerprint: record.requestFingerprint, response: data),
                                    handle: record.handle, claimID: claimID) else { return nil }
        return data
    }

    private func updateBroadcastLocked(_ operation: Operation, handle: RequestHandle, claimID: UUID) -> Bool {
        for _ in 0..<2 {
            if (try? updateLocked(for: (operation, handle, claimID), failureRecovery: .readBack)) == true { return true }
        }
        return false
    }

    private enum Operation {
        case reserve(key: Key, automatic: Bool, attempt: String, fingerprint: Data, responseOwnerDigest: Data,
                     admissionDeadline: Date, authority: RequestAuthorityVersion, lockFile: ExtensionRequestStoreFiles.NonceLockIdentity)
        case notSubmitted(transactionHash: String, fingerprint: Data, response: Data)
        case checkpoint(transactionHash: String), settle(Settlement, fingerprint: Data), observeReleasedOwner
        case publishedUnknown(hash: String, digest: Data, fingerprint: Data)
    }

    func currentUptime() throws -> TimeInterval {
        let uptime = systemUptime()
        guard uptime.isFinite, uptime >= 0 else { throw CocoaError(.fileReadUnknown) }
        return uptime
    }

    func maintainLocked() {
        _ = try? updateLocked(for: nil, failureRecovery: .readBack)
        guard let aliases = try? files.nonceOwnerLinksLocked(), !aliases.isEmpty, let storage = files.nonceStorage,
              let index = try? storage.readLocked().index else { return }
        let active = Set(index.reservations.filter { $0.phase == .reserved || $0.phase == .broadcasting }
            .map { files.nonceOwnerURL($0.owner).lastPathComponent })
        for alias in aliases where !active.contains(alias.lastPathComponent) { files.removeOperationLockLocked(at: alias) }
    }

    func settleVerifiedBroadcastLocked(_ settlement: Settlement, handle: RequestHandle, fingerprint: Data) throws -> Bool {
        guard let storage = files.nonceStorage else { throw CocoaError(.fileReadUnknown) }
        let read = try storage.readLocked()
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        guard let position = index.reservations.firstIndex(where: { $0.owner == handle }) else { return false }
        let entry = index.reservations[position]
        guard entry.requestFingerprint == fingerprint, entry.matches(settlement) else { return false }
        let uptime = try currentUptime()
        guard index.reservations[position].apply(settlement, at: uptime) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if index.reservations[position] != entry {
            try storage.publishLocked(index, replacing: read)
        }
        return true
    }

    private func hasPriorNonceActivityLocked() throws -> Bool {
        if try files.nonceBroadcastLock(exclusive: true) == nil { return true }
        let locks = try FileManager.default.contentsOfDirectory(at: files.operationLockDirectoryURL, includingPropertiesForKeys: nil)
        if locks.contains(where: { ExtensionRequestStoreFiles.isOperationLockName($0.lastPathComponent) }) { return true }
        if try !files.nonceOwnerLinksLocked().isEmpty { return true }
        let urls = try FileManager.default.contentsOfDirectory(at: files.profileDirectoryURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var codec = ExtensionRequestProfileCodec()
        for url in urls {
            guard let identity = files.profileFileIdentity(for: url) else { continue }
            guard case .data(let data) = files.readProfileDataLocked(at: url),
                  let profile = codec.decodeProfile(data, expectedIdentifier: identity.identifier, recoverAuthority: true)?.profile else {
                return true
            }
            if profile.state.records.contains(where: { $0.nonceIssuanceGeneration != nil }) { return true }
        }
        return false
    }

    private func issuanceIndexLocked(in storage: Storage, read: Storage.Read, now: @autoclosure () -> Date) throws
        -> (index: Index, digest: Data)? {
        var index: Index
        if let stored = read.index, let digest = read.digest {
            guard let deadline = stored.prunedAdmissionDeadline, now() < Self.responseRecoveryDeadline(deadline) else { return (stored, digest) }
            index = stored
            guard index.issuanceGeneration < UInt64.max else { throw CocoaError(.fileWriteOutOfSpace) }
            index.retiredIssuance.removeAll { $0.deadline <= deadline }
            index.retiredIssuance.append(.init(generation: index.issuanceGeneration, deadline: deadline))
            index.issuanceGeneration += 1
            index.issuanceEpoch = UUID()
            index.prunedAdmissionDeadline = nil
        } else if read.verified, read.snapshot == .missing {
            guard read.witness == nil, try !hasPriorNonceActivityLocked() else { return nil }
            index = Index(epoch: UUID())
        } else {
            return nil
        }
        let digest = try storage.publishLocked(index, replacing: read)
        return (index, digest)
    }

    func configurationEpochLocked() -> UUID? {
        guard let storage = files.nonceStorage else { return nil }
        let identity = storage.fileIdentity()
        if let cached = storage.cachedEpochLocked(for: identity, now: clock()) { return cached }
        guard let read = try? storage.readLocked() else { return nil }
        let epoch: UUID
        let deadline: Date?
        let digest: Data
        let issued: (index: Index, digest: Data)?
        do { issued = try issuanceIndexLocked(in: storage, read: read, now: clock()) }
        catch { return nil }
        if let issued {
            epoch = issued.index.issuanceEpoch
            deadline = issued.index.prunedAdmissionDeadline.map(Self.responseRecoveryDeadline)
            digest = issued.digest
        } else {
            var current = read
            if current.quarantine == nil {
                _ = try? updateLocked(for: nil, failureRecovery: .readBack, recoveryRead: current)
                guard let refreshed = try? storage.readLocked() else { return nil }
                current = refreshed
            }
            guard let quarantine = current.quarantine, let verifiedDigest = current.digest else { return nil }
            epoch = quarantine.recoveryEpoch
            deadline = nil
            digest = verifiedDigest
        }
        storage.cacheEpochLocked(epoch, deadline: deadline, digest: digest, identity: identity)
        return epoch
    }

    func clearPreviousReservationLocked(_ handle: RequestHandle, held: FileDescriptorMetadata) throws {
        guard let storage = files.nonceStorage else { throw CocoaError(.fileReadUnknown) }
        let read = try storage.readLocked()
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        guard let position = index.reservations.firstIndex(where: { $0.owner == handle }) else { return }
        let prior = index.reservations[position]
        guard prior.phase == .reserved, prior.lockIdentity.matches(held) ||
                files.nonceOwnerStatusLocked(handle: handle, identity: prior.lockIdentity) == .unlocked
        else { throw CocoaError(.fileReadCorruptFile) }
        index.reservations.remove(at: position)
        try storage.publishLocked(index, replacing: read)
    }

    func recoveryIndexLocked(at now: Date) -> Index? {
        guard let storage = files.nonceStorage, let read = try? storage.readLocked() else { return nil }
        do {
            if let issued = try issuanceIndexLocked(in: storage, read: read, now: now) { return issued.index }
            guard try updateLocked(for: nil, failureRecovery: .readBack, recoveryRead: read) else { return nil }
            return try storage.readLocked().index
        } catch { return nil }
    }

    private func requireExpiredNonceQuarantine(at url: URL, read: Storage.Read,
                                               handle: RequestHandle?, publish: (Data) throws -> Void) throws -> UUID {
        if case .missing = read.snapshot {
            guard case .missing = files.regularFileStatusLocked(at: url) else { throw CocoaError(.fileReadCorruptFile) }
        } else {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.referenceCount] as? Int == 1 else { throw CocoaError(.fileReadCorruptFile) }
        }
        let stored = read.quarantine
        let primary = try FileManager.default.contentsOfDirectory(at: files.operationLockDirectoryURL, includingPropertiesForKeys: nil)
            .filter { ExtensionRequestStoreFiles.isOperationLockName($0.lastPathComponent) }
        let locks = try primary + files.nonceOwnerLinksLocked()
        let broadcasterActive = try files.nonceBroadcastLock(exclusive: true) == nil
        let ownersReleased = !broadcasterActive && locks.allSatisfy { $0 == handle.map(files.operationLockURL) || $0 == handle.map(files.nonceOwnerURL) ||
            files.operationLockStatusLocked(at: $0) == .unlocked }
        let uptime = try currentUptime()
        var quarantine = stored ?? Quarantine(recoveryEpoch: UUID(), nonceQuarantineStartUptime: uptime, waitingForPriorOwners: !ownersReleased)
        if broadcasterActive {
            quarantine.waitingForPriorOwners = true
        } else if quarantine.waitingForPriorOwners, ownersReleased {
            quarantine.nonceQuarantineStartUptime = uptime
            quarantine.waitingForPriorOwners = false
        }
        let elapsed = Self.elapsedTime(since: &quarantine.nonceQuarantineStartUptime, at: uptime)
        if stored != quarantine {
            try publish(ExtensionRequestProfileCodec.encode(quarantine))
        }
        guard ownersReleased, elapsed >= Self.reservationHorizon else { throw CocoaError(.fileReadCorruptFile) }
        return quarantine.recoveryEpoch
    }

    private func reconcileSettlementsLocked(_ candidates: [Int], in entries: inout [Entry], at uptime: TimeInterval) {
        for (identifier, indices) in Dictionary(grouping: candidates, by: { entries[$0].profileIdentifier }) {
            var codec = ExtensionRequestProfileCodec()
            guard case .data(let data) = files.readProfileDataLocked(at: files.profileURL(identifier)),
                  let profile = codec.decodeProfile(data, expectedIdentifier: identifier, recoverAuthority: false)?.profile else { continue }
            let records = profile.state.records.filter { $0.pendingEthereumSettlement != nil }
            guard !records.isEmpty, files.synchronizeProfileLocked(identifier) else { continue }
            for index in indices {
                let entry = entries[index]
                guard let record = records.first(where: { $0.handle == entry.owner && $0.requestFingerprint == entry.requestFingerprint }),
                      let receipt = record.pendingEthereumSettlement else { continue }
                let receivedAt = receipt.protectedAtUptime <= uptime ? receipt.protectedAtUptime : 0
                _ = entries[index].apply(receipt.settlement, at: max(entry.protectedAtUptime, receivedAt))
            }
        }
    }

    func prunableNonceOwnersLocked(_ expired: [Entry], at uptime: TimeInterval) -> Set<RequestHandle> {
        let now = clock()
        let candidates = expired.filter {
            $0.phase == .reserved || Self.responseRecoveryExpired($0.admissionDeadline, elapsed: uptime - $0.protectedAtUptime, now: now)
        }
        var removable = Set<RequestHandle>()
        for (identifier, entries) in Dictionary(grouping: candidates, by: \.profileIdentifier) {
            let read = files.readProfileDataLocked(at: files.profileURL(identifier))
            if case .missing = read {
                removable.formUnion(entries.map(\.owner))
                continue
            }
            if case .unavailable = read { continue }
            var codec = ExtensionRequestProfileCodec()
            guard case .data(let data) = read,
                  let profile = codec.decodeProfile(data, expectedIdentifier: identifier, recoverAuthority: true)?.profile else {
                for entry in entries where uptime - entry.protectedAtUptime >= ExtensionBridge.responseExpiry {
                    removable.insert(entry.owner)
                }
                continue
            }
            var prunable = [RequestHandle]()
            for entry in entries {
                let needsEvidence = profile.state.records.contains { record in
                    guard record.enqueueAttempt == entry.enqueueAttempt else { return false }
                    if record.handle != entry.owner { return record.state.isActive && entry.phase != .reserved }
                    guard record.requestFingerprint == entry.requestFingerprint else { return false }
                    switch record.state {
                    case .broadcastPrepared(let claimID, _, _, _): return claimID == entry.claimID
                    case .pending, .claimed: return entry.phase != .reserved
                    case .completed: return record.pendingEthereumSettlement != nil
                    }
                }
                if !needsEvidence { prunable.append(entry.owner) }
            }
            if !prunable.isEmpty, files.synchronizeProfileLocked(identifier) {
                removable.formUnion(prunable)
            }
        }
        return removable
    }

    private func ownerStatusLocked(for entry: Entry) -> ExtensionRequestStoreFiles.OperationLockStatus {
        if let identity = entry.activeLock {
            return files.nonceOwnerStatusLocked(handle: entry.owner, identity: identity)
        }
        return files.operationLockStatusLocked(handle: entry.owner)
    }

    private func maintainReservationsLocked(
        _ original: [Entry], prunedAdmissionDeadline: inout Date?,
        operation: Operation?, pendingOwners: Set<RequestHandle>
    ) throws -> (entries: [Entry], ownersCheckedAt: TimeInterval) {
        let contestedKey: Key?
        if case .reserve(let key, _, _, _, _, _, _, _)? = operation { contestedKey = key }
        else { contestedKey = nil }
        var candidates = [Int]()
        var expired = [Int]()
        var holdsToRenew = [Int]()
        let scanStartedAt = try currentUptime()
        var entries = original.enumerated().map { position, entry in
            var entry = entry
            if entry.phase == .broadcasting {
                if ownerStatusLocked(for: entry) == .unlocked {
                    entry.phase = .retained
                    holdsToRenew.append(position)
                    candidates.append(position)
                }
                return entry
            }
            if (entry.phase == .retained && (operation == nil || entry.key == contestedKey)) || pendingOwners.contains(entry.owner) {
                candidates.append(position)
            }
            let elapsed = Self.elapsedTime(since: &entry.protectedAtUptime, at: scanStartedAt)
            if elapsed >= Self.reservationHorizon {
                if ownerStatusLocked(for: entry) == .unlocked {
                    expired.append(position)
                } else {
                    holdsToRenew.append(position)
                }
            }
            return entry
        }
        let ownersCheckedAt = try currentUptime()
        for position in holdsToRenew { entries[position].protectedAtUptime = ownersCheckedAt }
        reconcileSettlementsLocked(candidates, in: &entries, at: ownersCheckedAt)
        if !expired.isEmpty {
            let expiredEntries = expired.map { entries[$0] }
            let removable = prunableNonceOwnersLocked(expiredEntries, at: ownersCheckedAt)
            for entry in expiredEntries where removable.contains(entry.owner) && entry.phase != .reserved {
                prunedAdmissionDeadline = max(prunedAdmissionDeadline ?? entry.admissionDeadline, entry.admissionDeadline)
            }
            entries.removeAll { removable.contains($0.owner) }
        }
        return (entries, ownersCheckedAt)
    }

    func reconcilePendingLocked(_ owners: Set<RequestHandle>) throws -> Index? {
        guard let storage = files.nonceStorage else { return nil }
        _ = try updateLocked(for: nil, failureRecovery: .readBack, pendingOwners: owners)
        return try storage.readLocked().index
    }

    private func updateLocked(
        for request: (operation: Operation, handle: RequestHandle, claimID: UUID)?,
        failureRecovery: ExtensionRequestStoreFiles.WriteFailureRecovery,
        recoveryRead: Storage.Read? = nil,
        pendingOwners: Set<RequestHandle> = []
    ) throws -> Bool {
        guard let storage = files.nonceStorage else { throw CocoaError(.fileReadUnknown) }
        let read = try recoveryRead ?? storage.readLocked()
        let snapshot = read.snapshot
        let verified = read.verified
        func publish(_ data: Data) throws {
            try storage.publishLocked(data, replacing: read, failureRecovery: failureRecovery)
        }
        func requireExpiredQuarantine() throws -> UUID {
            try requireExpiredNonceQuarantine(at: storage.indexURL, read: read, handle: request?.handle, publish: publish)
        }
        if request == nil, recoveryRead == nil, verified, snapshot == .missing, read.witness == nil { return false }
        let storedIndex = read.index
        var index = try storedIndex ?? Index(epoch: requireExpiredQuarantine())
        let original = index.reservations

        var entries: [Entry]
        let ownersCheckedAt: TimeInterval
        (entries, ownersCheckedAt) = try maintainReservationsLocked(
            original, prunedAdmissionDeadline: &index.prunedAdmissionDeadline,
            operation: request?.operation, pendingOwners: pendingOwners
        )
        let accepted: Bool
        var capacityExceeded = false
        if let (operation, handle, claimID) = request {
            switch operation {
            case .reserve(let key, let automatic, let attempt, let fingerprint, let responseOwnerDigest, let admissionDeadline, let authority, let lockFile):
                guard authority.ethereumNonceEpoch == ExtensionRequestProfile.ethereumNonceStamp(index.recoveryEpoch, context: authority.context)
                else { throw CocoaError(.fileReadCorruptFile) }
                let reservation = Entry(key: key, requestID: handle.id, token: handle.token,
                    profileIdentifier: handle.profileIdentifier, claimID: claimID, enqueueAttempt: attempt, requestFingerprint: fingerprint,
                    responseOwnerDigest: responseOwnerDigest, lockIdentity: lockFile, admissionDeadline: admissionDeadline,
                    phase: .reserved, protectedAtUptime: ownersCheckedAt)
                let conflict = try entries.contains { entry in
                    try entry.conflicts(with: reservation, automatic: automatic) {
                        switch ownerStatusLocked(for: entry) {
                        case .held: return true
                        case .unlocked: return false
                        case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
                        }
                    }
                }
                if !conflict {
                    var remaining = entries.filter { $0.owner != handle && !$0.belongsToAttempt(attempt, in: handle.profileIdentifier) }
                    if index.canReserve(reservation, alongside: remaining) {
                        try files.retainNonceOwnerLocked(lockFile, handle: handle)
                        remaining.append(reservation)
                        entries = remaining
                    } else {
                        capacityExceeded = true
                    }
                }
                accepted = !conflict && !capacityExceeded
            case .notSubmitted(let transactionHash, let fingerprint, let response):
                guard let slot = entries.firstIndex(where: { $0.owner == handle && $0.claimID == claimID }),
                      entries[slot].requestFingerprint == fingerprint,
                      let hash = WalletEncoding.hexData(transactionHash), hash.count == 32,
                      Settlement.rejection(response, id: handle.id) != nil else { return false }
                switch entries[slot].phase {
                case .reserved:
                    entries[slot].transactionHash = hash
                    entries[slot].rejectionResponse = response
                    entries[slot].phase = .rejected
                    entries[slot].protectedAtUptime = ownersCheckedAt
                case .rejected:
                    guard entries[slot].transactionHash == hash, entries[slot].rejectionResponse == response,
                          entries[slot].fullRejectionDigest == nil else { return false }
                default: return false
                }
                accepted = true
            case .checkpoint, .settle:
                guard let index = entries.firstIndex(where: { $0.owner == handle && $0.claimID == claimID }) else {
                    _ = try requireExpiredQuarantine()
                    throw CocoaError(.fileReadCorruptFile)
                }
                if case .checkpoint(let transactionHash) = operation {
                    guard entries[index].phase == .reserved || entries[index].phase == .broadcasting,
                          files.nonceOwnerStatusLocked(handle: handle, identity: entries[index].lockIdentity) == .held,
                          let hash = WalletEncoding.hexData(transactionHash), hash.count == 32,
                          entries[index].transactionHash.map({ $0 == hash }) != false else { throw CocoaError(.fileReadCorruptFile) }
                    entries[index].transactionHash = hash
                    entries[index].phase = .broadcasting
                } else if case .settle(let settlement, let fingerprint) = operation {
                    guard entries[index].requestFingerprint == fingerprint else { throw CocoaError(.fileReadCorruptFile) }
                    if entries[index].phase == .reserved {
                        _ = try requireExpiredQuarantine()
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    guard entries[index].apply(settlement, at: ownersCheckedAt) else { throw CocoaError(.fileReadCorruptFile) }
                }
                accepted = true
            case .publishedUnknown(let hash, let digest, let fingerprint):
                guard let slot = entries.firstIndex(where: { $0.owner == handle && $0.claimID == claimID }),
                      entries[slot].requestFingerprint == fingerprint, entries[slot].outcome.transactionHash == hash,
                      entries[slot].phase == .broadcasting || entries[slot].phase == .retained,
                      entries[slot].unknownResponseDigest == nil || entries[slot].unknownResponseDigest == digest else { return false }
                entries[slot].unknownResponseDigest = digest
                accepted = true
            case .observeReleasedOwner:
                accepted = true
            }
        } else {
            accepted = entries != storedIndex?.reservations
        }
        if accepted || entries != original {
            if case .data = snapshot, let storedIndex, entries == storedIndex.reservations {
                try storage.synchronizeLocked()
            } else {
                index.reservations = entries
                try storage.publishLocked(index, replacing: read, failureRecovery: failureRecovery)
                let owners = Set(entries.map(\.owner))
                for entry in original where !owners.contains(entry.owner) { files.removeOperationLockLocked(at: files.nonceOwnerURL(entry.owner)) }
            }
        }
        if capacityExceeded { throw CocoaError(.fileWriteOutOfSpace) }
        return accepted
    }
}

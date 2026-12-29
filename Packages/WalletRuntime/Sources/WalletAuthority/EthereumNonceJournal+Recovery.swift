import Foundation
import WalletDomain
import WalletStorageSupport

extension EthereumNonceJournal {
    func restoreBroadcastsLocked(
        in profile: inout ExtensionRequestProfile,
        startedAt: ExtensionRequestProfile.ClockSample,
        ownerReleased: (RequestHandle) -> Bool,
        recordOwnerRelease: (RequestHandle, Bool) -> Void,
        interrupting: (ExtensionRequestProfile.Record) -> Bool,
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
        guard var snapshot = recoveryIndexLocked(at: now) else {
            profile.deferredEthereumRequests = Set(candidates.map { profile.state.records[$0].handle })
            profile.ethereumRequestsWithoutEvidence = profile.deferredEthereumRequests
            return false
        }
        var changed = false
        for index in candidates.reversed() {
            let record = profile.state.records[index]
            func decision() -> Recovery {
                do {
                    return try recoveryLocked(handle: record.handle, record: record, snapshot: snapshot, now: now,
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
                    observeReleasedOwnerLocked(handle: record.handle, claimID: original.claimID)
                }
                guard let refreshed = recoveryIndexLocked(at: now),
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

    private func recoveryLocked(handle: RequestHandle, record: ExtensionRequestProfile.Record?, snapshot: Index,
                                now: Date, interrupting: Bool = false, observeOwner: (Bool) -> Void = { _ in }) throws -> Recovery {
        let entry = snapshot.reservation(for: handle)
        func ownerStatus() -> ExtensionRequestStoreFiles.OperationLockStatus {
            let lock = entry?.activeLock
            let status = lock.map { files.nonceOwnerStatusLocked(handle: handle, identity: $0) } ?? files.operationLockStatusLocked(handle: handle)
            observeOwner(status == .unlocked)
            return status
        }
        func terminal(_ receipt: Receipt, retention: ReceiptRetention?) throws -> Recovery {
            guard var retention else { return .terminal(receipt, retention: nil) }
            if try retention.isExpired(at: now, uptime: currentUptime) {
                return .expired(receipt, retention: retention)
            }
            return .terminal(receipt, retention: retention)
        }

        guard let entry else {
            guard let record, let deadline = record.recoveredReceipt?.admissionDeadline ?? record.state.request?.request(for: record).admissionDeadline
            else { return .missing }
            if let reservation = snapshot.reservation(for: record.enqueueAttempt, in: handle.profileIdentifier) {
                if reservation.reachedCheckpoint || reservation.requestFingerprint != record.requestFingerprint {
                    switch ownerStatus() {
                    case .held: return .deferred(withoutEvidence: false)
                    case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
                    case .unlocked: break
                    }
                    return .terminal(.unknown(useCheckpoint: false), retention: nil)
                }
                if let lock = reservation.activeLock, files.nonceOwnerStatusLocked(handle: reservation.owner, identity: lock) != .unlocked {
                    return .deferred(withoutEvidence: false)
                }
            }
            let sameEpoch = record.authority.ethereumNonceEpoch == ExtensionRequestProfile.ethereumNonceStamp(snapshot.recoveryEpoch, context: record.authority.context)
            if sameEpoch, !snapshot.sweptAdmission(generation: record.nonceIssuanceGeneration, deadline: deadline) { return .missing }
            let status = ownerStatus()
            if status != .unlocked, !interrupting || record.state.responseData == nil {
                guard status == .held else { throw CocoaError(.fileReadUnknown) }
                return .deferred(withoutEvidence: true)
            }
            let retention: ReceiptRetention? = sameEpoch ? .init(admissionDeadline: deadline, protectedAtUptime: nil) : nil
            return try terminal(.unknown(useCheckpoint: true), retention: retention)
        }

        var receipt = Receipt.journal(entry.outcome)
        var preparedHash: String?
        if let record {
            guard entry.requestFingerprint == record.requestFingerprint, entry.enqueueAttempt == record.enqueueAttempt,
                  entry.responseOwnerDigest == record.responseOwnerDigest
            else { return .deferred(withoutEvidence: false) }
            if case .completed(_, let stored, _) = record.state {
                guard let verified = entry.completedReceipt(stored) else { return .deferred(withoutEvidence: false) }
                receipt = verified
            } else if case .broadcastPrepared(let claimID, _, let stored, _) = record.state {
                guard claimID == entry.claimID, let json = ExtensionRequestProfileCodec.responseJSON(stored, id: handle.id),
                      let hash = ExtensionRequestProfileCodec.checkpointHash(in: json, allowResult: entry.reachedCheckpoint),
                      entry.outcome.transactionHash.map({ $0 == hash }) != false else { return .deferred(withoutEvidence: false) }
                preparedHash = hash
            }
        }
        if entry.activeLock != nil {
            let status = ownerStatus()
            if entry.phase == .reserved, let record, preparedHash == nil, record.state.isActive { return .missing }
            if entry.phase == .reserved, interrupting, let preparedHash { return .undispatched(hash: preparedHash) }
            if entry.phase == .broadcasting, record?.state.isActive == true, status != .unlocked {
                return .checkpoint(claimID: entry.claimID, outcome: entry.outcome, delivery: status == .held ? .pending : .unavailable)
            }
            switch status {
            case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
            case .held:
                if case .stored = receipt { return .terminal(receipt, retention: nil) }
                return .pending
            case .unlocked:
                if entry.phase == .broadcasting { return .releasedBroadcast(receipt) }
                if let preparedHash { return .undispatched(hash: preparedHash) }
                return .missing
            }
        }

        let result = try terminal(receipt, retention: entry.receiptRetention)
        if case .terminal = result, entry.phase != .rejected, record?.state.isActive == true,
           preparedHash == nil || entry.phase == .retained, ownerStatus() != .unlocked {
            return .checkpoint(claimID: entry.claimID, outcome: entry.outcome, delivery: .ready)
        }
        return result
    }

    func responseLocked(handle: RequestHandle, ownerDigest: Data, matching record: ExtensionRequestProfile.Record? = nil) throws -> Recovery {
        guard let storage = files.nonceStorage else { throw CocoaError(.fileReadUnknown) }
        var read = try storage.readLocked(sealPublication: false)
        if read.verified, read.snapshot == .missing {
            guard try files.nonceBroadcastLock(exclusive: true) != nil else { throw CocoaError(.fileLocking) }
            return .missing
        }
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        let position = index.reservations.firstIndex { $0.owner == handle }
        let entry = position.map { index.reservations[$0] }
        guard entry.map({ $0.responseOwnerDigest == ownerDigest }) != false else { return .missing }
        let decision = try recoveryLocked(handle: handle, record: record, snapshot: index, now: clock())
        switch decision {
        case .missing, .pending, .deferred, .checkpoint(_, _, .pending), .checkpoint(_, _, .unavailable): return decision
        default: break
        }

        do {
            if read.needsSeal {
                let sealed = try storage.readLocked()
                guard sealed.verified, sealed.digest == read.digest else { throw CocoaError(.fileReadCorruptFile) }
                read = sealed
            }
            if let position {
                let original = index.reservations[position]
                if case .releasedBroadcast(let receipt) = decision {
                    index.reservations[position].phase = .retained
                    index.reservations[position].protectedAtUptime = try currentUptime()
                    try storage.publishLocked(index, replacing: read)
                    return .terminal(receipt, retention: index.reservations[position].receiptRetention)
                }
                if original.receiptRetention != nil {
                    let uptime = try currentUptime()
                    _ = Self.elapsedTime(since: &index.reservations[position].protectedAtUptime, at: uptime)
                    if case .expired = decision, files.operationLockStatusLocked(handle: handle) == .unlocked,
                       prunableNonceOwnersLocked([index.reservations[position]], at: uptime).contains(handle) {
                        index.reservations.remove(at: position)
                        index.prunedAdmissionDeadline = max(index.prunedAdmissionDeadline ?? original.admissionDeadline, original.admissionDeadline)
                        try storage.publishLocked(index, replacing: read)
                        files.removeOperationLockLocked(at: files.nonceOwnerURL(handle))
                        return decision
                    }
                    if index.reservations[position].protectedAtUptime != original.protectedAtUptime {
                        try storage.publishLocked(index, replacing: read)
                        return decision
                    }
                }
            }
        } catch {
            guard let entry, case .uncertain(let hash) = entry.outcome else { throw error }
            let observed = try storage.readLocked(sealPublication: false)
            guard let current = observed.index?.reservations.first(where: { $0.owner == handle }),
                  current.responseOwnerDigest == ownerDigest, current.claimID == entry.claimID,
                  current.requestFingerprint == entry.requestFingerprint, case .uncertain(hash) = current.outcome,
                  current.phase == .retained || files.nonceOwnerStatusLocked(handle: handle, identity: current.lockIdentity) == .unlocked,
                  files.synchronizeFileLocked(at: storage.indexURL) else { throw error }
            var retention = current.receiptRetention
            if try retention?.isExpired(at: clock(), uptime: currentUptime) == true, let retention {
                return .expired(.journal(current.outcome), retention: retention)
            }
            return .terminal(.journal(current.outcome), retention: retention)
        }
        guard files.synchronizeFileLocked(at: storage.indexURL) else { throw CocoaError(.fileReadUnknown) }
        return decision
    }

    func clearPublishedSettlementsLocked(in profile: inout ExtensionRequestProfile) -> Bool {
        let pending = profile.state.records.indices.filter { profile.state.records[$0].pendingEthereumSettlement != nil }
        guard !pending.isEmpty, let storage = files.nonceStorage,
              let journal = try? reconcilePendingLocked(Set(pending.map { profile.state.records[$0].handle })) else { return false }
        let entries = Dictionary(uniqueKeysWithValues: journal.reservations.map { ($0.owner, $0) })
        var timerChanged = false
        let removable = pending.filter { index in
            let record = profile.state.records[index]
            guard var receipt = record.pendingEthereumSettlement else { return false }
            let settlement = receipt.settlement
            guard let entry = entries[record.handle] else {
                let epoch = ExtensionRequestProfile.ethereumNonceStamp(journal.recoveryEpoch, context: record.authority.context)
                let deadline = settlement.admissionDeadline
                if record.authority.ethereumNonceEpoch != epoch {
                    guard let uptime = try? currentUptime() else { return false }
                    let previousStart = receipt.protectedAtUptime
                    let elapsed = Self.elapsedTime(since: &receipt.protectedAtUptime, at: uptime)
                    if receipt.protectedAtUptime != previousStart {
                        profile.state.records[index].pendingEthereumSettlement = receipt
                        timerChanged = true
                    }
                    return Self.responseRecoveryExpired(deadline, elapsed: elapsed, now: clock())
                }
                return clock() >= Self.responseRecoveryDeadline(deadline) &&
                    journal.sweptAdmission(generation: record.nonceIssuanceGeneration, deadline: deadline)
            }
            guard entry.requestFingerprint == record.requestFingerprint, entry.matches(settlement) else { return false }
            if let digest = settlement.unknownResponseDigest, entry.unknownResponseDigest != digest { return false }
            switch (entry.phase, settlement.outcome) {
            case (.accepted, .accepted), (.retained, .uncertain), (.accepted, .uncertain), (.rejected, .uncertain): return true
            case (.rejected, .rejected(let data, let digest)): return entry.rejectionResponse == data && entry.fullRejectionDigest == digest
            default: return false
            }
        }
        guard !removable.isEmpty, files.synchronizeFileLocked(at: storage.indexURL) else { return timerChanged }
        for index in removable { profile.state.records[index].pendingEthereumSettlement = nil }
        return true
    }

    func recoveredReceiptExpiredLocked(_ retention: inout ReceiptRetention, record: ExtensionRequestProfile.Record, now: Date) throws -> Bool {
        let wallExpired = now >= Self.responseRecoveryDeadline(retention.admissionDeadline)
        guard var start = retention.protectedAtUptime else { return wallExpired }
        let uptime = try currentUptime()
        if wallExpired || uptime < start, let storage = files.nonceStorage, let read = try? storage.readLocked(), var index = read.index {
            if let position = index.reservations.firstIndex(where: { $0.owner == record.handle }) {
                let entry = index.reservations[position]
                if entry.requestFingerprint == record.requestFingerprint, let current = entry.receiptRetention,
                   current.admissionDeadline == retention.admissionDeadline, let protected = current.protectedAtUptime {
                    start = protected
                    if uptime < protected {
                        index.reservations[position].protectedAtUptime = 0
                        try storage.publishLocked(index, replacing: read)
                    }
                }
            } else if record.authority.ethereumNonceEpoch == ExtensionRequestProfile.ethereumNonceStamp(index.recoveryEpoch, context: record.authority.context),
                      index.sweptAdmission(generation: record.nonceIssuanceGeneration, deadline: retention.admissionDeadline) {
                retention.protectedAtUptime = nil
                return wallExpired
            }
        }
        retention.protectedAtUptime = start
        return retention.isExpired(at: now) { uptime }
    }
}

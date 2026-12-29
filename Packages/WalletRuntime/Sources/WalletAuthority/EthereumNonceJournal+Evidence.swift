import CryptoKit
import Foundation
import WalletDomain

extension EthereumNonceJournal {
    struct Key: Codable, Equatable {
        let chainID: Int
        let address: Data
        let nonce: Data

        var isValid: Bool { chainID > 0 && address.count == 20 && nonce.count == 32 }
    }

    struct Settlement: Codable, Equatable, Sendable {
        enum Outcome: Codable, Equatable, Sendable { case accepted, uncertain, rejected(Data, fullResponseDigest: Data?) }

        let claimID: UUID
        let admissionDeadline: Date
        let transactionHash: Data
        let outcome: Outcome
        var unknownResponseDigest: Data?

        func matches(_ response: ResponseToExtension, encoded: Data) -> Bool {
            guard transactionHash.count == 32, unknownResponseDigest.map({ $0.count == SHA256.Digest.byteCount }) != false,
                  response.approvalCommitted, response.provider == .ethereum,
                  response.name == SafariRequest.Ethereum.Method.signTransaction.rawValue else { return false }
            switch (outcome, response.payload) {
            case (.accepted, .result(.string(let hash))):
                return WalletEncoding.hexData(hash) == transactionHash
            case (.accepted, .error(let error)):
                return Self.verifiesUnknown(error, hash: transactionHash, encoded: encoded, digest: unknownResponseDigest)
            case (.rejected(let data, let digest), .error(let error)):
                guard Self.rejection(data, id: response.id) != nil,
                      digest.map({ $0.count == SHA256.Digest.byteCount }) != false else { return false }
                return Self.matchesRejection(encoded, journal: data, fullDigest: digest) ||
                    Self.verifiesUnknown(error, hash: transactionHash, encoded: encoded, digest: unknownResponseDigest)
            case (.uncertain, .error): return unknownResponseDigest == Data(SHA256.hash(data: encoded))
            default: return false
            }
        }

        fileprivate static func isCheckpointResponse(_ error: ProviderResponseError, hash: Data) -> Bool {
            struct Checkpoint: Decodable { let transactionHash: String }
            guard error.code == ProviderResponseError.transactionSubmissionUnknownCode,
                  case .dataJSON(let json) = error.context,
                  let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: Data(json.utf8)) else { return false }
            return WalletEncoding.hexData(checkpoint.transactionHash) == hash
        }

        fileprivate static func verifiesUnknown(_ error: ProviderResponseError, hash: Data, encoded: Data, digest: Data?) -> Bool {
            guard let digest, isCheckpointResponse(error, hash: hash) else { return false }
            return digest == Data(SHA256.hash(data: encoded))
        }

        fileprivate static func matchesRejection(_ stored: Data, journal: Data, fullDigest: Data?) -> Bool {
            if stored == journal { return true }
            guard stored.count > ExtensionResponseEncoder.maximumJournalRejectionBytes, let fullDigest else { return false }
            return Data(SHA256.hash(data: stored)) == fullDigest
        }

        static func rejection(_ data: Data, id: Int) -> ResponseToExtension? {
            guard data.count <= ExtensionResponseEncoder.maximumJournalRejectionBytes,
                  let response = ExtensionRequestProfileCodec.decodeResponseData(data, id: id),
                  response.provider == .ethereum, response.name == SafariRequest.Ethereum.Method.signTransaction.rawValue,
                  response.approvalCommitted, case .error = response.payload else { return nil }
            return response
        }
    }

    struct Entry: Codable, Equatable {
        enum Outcome {
            case reserved, uncertain(String), accepted(String), rejected(hash: String, response: Data)

            var transactionHash: String? {
                switch self {
                case .reserved: return nil
                case .uncertain(let hash), .accepted(let hash), .rejected(let hash, _): return hash
                }
            }
        }

        enum Phase: String, Codable {
            case reserved, broadcasting, retained, accepted, rejected
        }

        let key: Key
        let requestID: Int
        let token: RequestToken
        let profileIdentifier: UUID?
        let claimID: UUID
        let enqueueAttempt: String
        let requestFingerprint: Data
        let responseOwnerDigest: Data
        let lockIdentity: ExtensionRequestStoreFiles.NonceLockIdentity
        let admissionDeadline: Date
        var phase: Phase
        var transactionHash: Data?
        var rejectionResponse: Data?
        var fullRejectionDigest: Data?
        var unknownResponseDigest: Data?
        var protectedAtUptime: TimeInterval

        var owner: RequestHandle { RequestHandle(id: requestID, token: token, profileIdentifier: profileIdentifier) }

        var outcome: Outcome {
            guard let transactionHash else { return .reserved }
            let hash = "0x" + WalletEncoding.hexString(transactionHash)
            if let rejectionResponse { return .rejected(hash: hash, response: rejectionResponse) }
            return phase == .accepted ? .accepted(hash) : .uncertain(hash)
        }

        var receiptRetention: ReceiptRetention? {
            guard phase != .reserved, phase != .broadcasting else { return nil }
            return .init(admissionDeadline: admissionDeadline, protectedAtUptime: protectedAtUptime)
        }

        var activeLock: ExtensionRequestStoreFiles.NonceLockIdentity? { phase == .reserved || phase == .broadcasting ? lockIdentity : nil }
        var reachedCheckpoint: Bool { transactionHash != nil }

        func completedReceipt(_ data: Data) -> Receipt? {
            guard let hash = transactionHash,
                  let response = ExtensionRequestProfileCodec.decodeResponseData(data, id: requestID),
                  response.approvalCommitted, !response.authorizationFailure, response.provider == .ethereum,
                  response.name == SafariRequest.Ethereum.Method.signTransaction.rawValue else { return nil }
            switch response.payload {
            case .result(.string(let result)):
                return phase == .accepted && WalletEncoding.hexData(result) == hash ? .stored(data) : nil
            case .error(let error):
                if phase == .rejected, let rejectionResponse,
                   Settlement.matchesRejection(data, journal: rejectionResponse, fullDigest: fullRejectionDigest) {
                    return .stored(data)
                }
                if Settlement.verifiesUnknown(error, hash: hash, encoded: data, digest: unknownResponseDigest) {
                    return .stored(data)
                }
                // Recovery may have published the hash-only checkpoint after the full response write failed.
                if (phase == .broadcasting || phase == .retained),
                   Settlement.isCheckpointResponse(error, hash: hash) {
                    return .journal(outcome)
                }
                return nil
            default: return nil
            }
        }

        func belongsToAttempt(_ attempt: String, in profile: UUID?) -> Bool {
            profileIdentifier == profile && enqueueAttempt == attempt
        }

        func conflicts(with candidate: Entry, automatic: Bool, ownerIsHeld: () throws -> Bool) rethrows -> Bool {
            let matchesReservation = phase == .reserved && requestFingerprint == candidate.requestFingerprint
            if owner == candidate.owner { return !matchesReservation }
            let sameAttempt = belongsToAttempt(candidate.enqueueAttempt, in: candidate.profileIdentifier)
            if sameAttempt && !matchesReservation { return true }
            guard sameAttempt || key == candidate.key, phase != .rejected else { return false }
            if phase == .broadcasting { return true }
            if automatic, phase != .reserved,
               candidate.protectedAtUptime - protectedAtUptime < EthereumNonceJournal.reservationHorizon { return true }
            return try ownerIsHeld()
        }

        var settlementByteBudget: Int {
            // Includes fixed-width fields, plist keys, object references and offsets.
            let metadata = 1_024
            switch phase {
            case .accepted: return metadata + (unknownResponseDigest?.count ?? 0)
            case .rejected: return metadata + (rejectionResponse?.count ?? 0) + (fullRejectionDigest?.count ?? 0) + (unknownResponseDigest?.count ?? 0)
            case .reserved, .broadcasting, .retained: return metadata + ExtensionResponseEncoder.maximumJournalRejectionBytes + 2 * SHA256.Digest.byteCount
            }
        }

        var isValid: Bool {
            guard key.isValid, lockIdentity.processID > 0, ExtensionBridge.isValidEnqueueAttempt(enqueueAttempt),
                  requestFingerprint.count == SHA256.Digest.byteCount, responseOwnerDigest.count == SHA256.Digest.byteCount,
                  admissionDeadline.timeIntervalSince1970.isFinite,
                  protectedAtUptime.isFinite, protectedAtUptime >= 0,
                  unknownResponseDigest.map({ $0.count == SHA256.Digest.byteCount && phase != .reserved }) != false,
                  phase == .reserved ? transactionHash == nil : transactionHash?.count == 32 else { return false }
            guard phase == .rejected else { return rejectionResponse == nil && fullRejectionDigest == nil }
            return fullRejectionDigest.map { $0.count == SHA256.Digest.byteCount } != false &&
                rejectionResponse.flatMap { Settlement.rejection($0, id: requestID) } != nil
        }

        func matches(_ settlement: Settlement) -> Bool {
            claimID == settlement.claimID && transactionHash == settlement.transactionHash && admissionDeadline == settlement.admissionDeadline
        }

        mutating func apply(_ settlement: Settlement, at uptime: TimeInterval) -> Bool {
            guard matches(settlement) else { return false }
            let next: Phase
            switch settlement.outcome {
            case .accepted: next = .accepted
            case .uncertain: next = .retained
            case .rejected: next = .rejected
            }
            let keepFinalOutcome = (phase == .accepted || phase == .rejected) && next == .retained
            guard phase == next || phase == .broadcasting || phase == .retained || keepFinalOutcome else { return false }
            if phase == .rejected, case .rejected(let data, let digest) = settlement.outcome,
               rejectionResponse != data || fullRejectionDigest != digest { return false }
            if let digest = settlement.unknownResponseDigest {
                guard digest.count == SHA256.Digest.byteCount else { return false }
                if unknownResponseDigest == nil { unknownResponseDigest = digest }
            }
            if phase == next || keepFinalOutcome { return true }
            if case .rejected(let data, let digest) = settlement.outcome {
                rejectionResponse = data
                fullRejectionDigest = digest
            }
            phase = next
            protectedAtUptime = uptime
            return true
        }
    }

    struct RetiredIssuance: Codable {
        let generation: UInt64
        let deadline: Date
    }

    struct Index: Codable {
        let recoveryEpoch: UUID
        var issuanceEpoch: UUID
        var issuanceGeneration: UInt64 = 0
        var retiredIssuance: [RetiredIssuance] = []
        var prunedAdmissionDeadline: Date?
        var reservations: [Entry]

        init(epoch: UUID) {
            recoveryEpoch = epoch
            issuanceEpoch = epoch
            reservations = []
        }

        func sweptAdmission(generation: UInt64?, deadline: Date) -> Bool {
            guard let generation, generation <= issuanceGeneration else { return false }
            return prunedAdmissionDeadline.map { deadline <= $0 } == true ||
                retiredIssuance.contains { generation <= $0.generation && deadline <= $0.deadline }
        }

        func reservation(for handle: RequestHandle) -> Entry? {
            reservations.first { $0.owner == handle }
        }

        func reservation(for attempt: String, in profile: UUID?) -> Entry? {
            reservations.first { $0.belongsToAttempt(attempt, in: profile) }
        }

        var hasValidIssuanceHistory: Bool {
            prunedAdmissionDeadline?.timeIntervalSince1970.isFinite != false &&
                retiredIssuance.allSatisfy { $0.generation < issuanceGeneration && $0.deadline.timeIntervalSince1970.isFinite } &&
                zip(retiredIssuance, retiredIssuance.dropFirst()).allSatisfy { earlier, later in
                    earlier.generation < later.generation && earlier.deadline > later.deadline
                }
        }

        var hasValidReservations: Bool {
            var owners = Set<RequestHandle>()
            var attempts = [UUID?: Set<String>]()
            return reservations.allSatisfy { entry in
                entry.isValid && owners.insert(entry.owner).inserted &&
                    attempts[entry.profileIdentifier, default: []].insert(entry.enqueueAttempt).inserted
            }
        }

        func canReserve(_ reservation: Entry, alongside entries: [Entry]) -> Bool {
            let indexMetadata = 1_024 + (retiredIssuance.count + 1) * 256
            var needed = indexMetadata + reservation.settlementByteBudget
            for entry in entries {
                needed += entry.settlementByteBudget
            }
            return needed <= EthereumNonceJournal.maximumIndexBytes
        }
    }

    struct ReceiptRetention: Codable, Equatable, Sendable {
        let admissionDeadline: Date
        var protectedAtUptime: TimeInterval?

        mutating func isExpired(at now: Date, uptime: () throws -> TimeInterval) rethrows -> Bool {
            guard var start = protectedAtUptime else { return now >= EthereumNonceJournal.responseRecoveryDeadline(admissionDeadline) }
            let elapsed = EthereumNonceJournal.elapsedTime(since: &start, at: try uptime())
            protectedAtUptime = start
            return EthereumNonceJournal.responseRecoveryExpired(admissionDeadline, elapsed: elapsed, now: now)
        }
    }

    enum Receipt {
        case journal(Entry.Outcome), stored(Data), unknown(useCheckpoint: Bool)
    }

    enum Recovery {
        enum CheckpointDelivery { case pending, unavailable, ready }

        case missing, pending, deferred(withoutEvidence: Bool)
        case expired(Receipt, retention: ReceiptRetention)
        case undispatched(hash: String), releasedBroadcast(Receipt)
        case checkpoint(claimID: UUID, outcome: Entry.Outcome, delivery: CheckpointDelivery)
        case terminal(Receipt, retention: ReceiptRetention?)
    }

    static let reservationHorizon = ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew + ExtensionBridge.executionLifetime

    static func responseRecoveryDeadline(_ admissionDeadline: Date) -> Date {
        admissionDeadline.addingTimeInterval(ExtensionBridge.responseExpiry)
    }

    static func elapsedTime(since start: inout TimeInterval, at uptime: TimeInterval) -> TimeInterval {
        if uptime < start { start = 0 }
        return uptime - start
    }

    static func responseRecoveryExpired(_ admissionDeadline: Date, elapsed: TimeInterval, now: Date) -> Bool {
        now >= responseRecoveryDeadline(admissionDeadline) && elapsed >= ExtensionBridge.responseExpiry
    }
}

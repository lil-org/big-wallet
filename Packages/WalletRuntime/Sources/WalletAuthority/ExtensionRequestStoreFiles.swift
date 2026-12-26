import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import CryptoKit
import Darwin
import Foundation
import Synchronization

final class ExtensionRequestStoreFiles: Sendable {
    private typealias WalletAuthorityRemovalError = ExtensionRequestFileStore.WalletAuthorityRemovalError

    struct IO: Sendable {
        var replace: @Sendable (Data, URL) throws -> Void
        var synchronizePublishedFile: @Sendable (URL) throws -> Void
        var readSnapshot: @Sendable (URL, Int) -> RegularFileSnapshotReader.Result
        var removeItem: @Sendable (URL) throws -> Void

        init(persistence: DurableProfilePersistence?) {
            replace = { data, url in
                guard let persistence else { throw CocoaError(.fileWriteUnknown) }
                try persistence.replace(data, at: url)
            }
            synchronizePublishedFile = { url in
                guard let persistence else { throw CocoaError(.fileWriteUnknown) }
                try persistence.synchronizePublishedFile(at: url)
            }
            readSnapshot = { url, maximumBytes in
                persistence?.readSnapshot(at: url, maximumBytes: maximumBytes) ?? .unavailable
            }
            removeItem = { try FileManager.default.removeItem(at: $0) }
        }

        static func live(directoryBoundary: URL?) -> Self {
            Self(persistence: directoryBoundary.map { DurableProfilePersistence(directoryBoundary: $0) })
        }
    }

    enum ProfileDataRead {
        case missing
        case data(Data)
        case corrupt
        case unavailable
    }

    enum RevocationLedgerDataRead {
        case missing
        case data(Data)
        case unavailable
    }

    enum CustomNetworkReset: Codable {
        case committed(UUID?)
        case pending(previous: UUID?, proposed: UUID)
    }

    enum WriteFailureRecovery {
        case none
        case readBack
    }

    enum OperationLockStatus {
        case held, unlocked, unsafe, unavailable
    }

    enum RegularFileStatus {
        case missing, regular, unsafe, unavailable
    }

    enum DirectoryStatus {
        case missing, directory, unsafe, unavailable
    }

    struct ProfileFileIdentity {
        let identifier: UUID?
    }

    struct ProfileFileCandidate {
        let url: URL
        let identity: ProfileFileIdentity
    }

    private static let profileDirectoryName = "profiles-v10"
    private static let operationLockDirectoryName = "operation-locks-v10"
    private static let nonceOwnerPrefix = "ethereum-owner-"

    private let rootURL: URL?
    private let directoryBoundary: URL?
    private let storeLock: CrossProcessFileLock?
    private let lockTimeout: UInt64
    private let lockPoll: UInt64
    private let clock: @Sendable () -> Date
    private let systemUptime: @Sendable () -> TimeInterval
    private let io: IO
    private let cachedNonceEpoch = Mutex<(digest: Data, file: FileDescriptorMetadata, epoch: UUID, recoveryDeadline: Date?)?>(nil)
    private var fileManager: FileManager { FileManager.default }

    init(
        rootURL: URL?,
        directoryBoundary: URL?,
        dependencies: ExtensionRequestFileStore.Dependencies
    ) {
        self.rootURL = rootURL
        self.directoryBoundary = directoryBoundary
        lockTimeout = dependencies.crossProcessLockTimeoutNanoseconds
        lockPoll = dependencies.crossProcessLockPollNanoseconds
        clock = dependencies.clock
        systemUptime = dependencies.systemUptime
        io = dependencies.fileIO ?? .live(directoryBoundary: directoryBoundary)
        storeLock = dependencies.crossProcessLock ?? rootURL.map {
            CrossProcessFileLock(fileURL: $0.appendingPathComponent("bridge-v9.lock"), directoryBoundary: directoryBoundary)
        }
    }

    func discoverProfileCandidates() -> [ProfileFileCandidate] {
        guard rootURL != nil else { return [] }
        do {
            let attributes = try fileManager.attributesOfItem(
                atPath: profileDirectoryURL.path
            )
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                return []
            }
            return try fileManager.contentsOfDirectory(
                at: profileDirectoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).compactMap { url in
                guard let identity = profileFileIdentity(for: url) else { return nil }
                return ProfileFileCandidate(url: url, identity: identity)
            }
        } catch {
            return []
        }
    }

    func acquireOperationLeaseLocked(
        for record: ExtensionRequestProfile.Record
    ) -> ExtensionBridge.OperationLease? {
        guard prepareDirectoriesLocked() else { return nil }
        let url = operationLockURL(record.handle)
        switch regularFileStatusLocked(at: url) {
        case .missing, .regular:
            break
        case .unsafe, .unavailable:
            return nil
        }
        let lock = CrossProcessFileLock(fileURL: url, directoryBoundary: directoryBoundary)
        do {
            try lock.acquire(
                timeoutNanoseconds: lockTimeout,
                pollNanoseconds: lockPoll
            )
            if record.nonceIssuanceGeneration != nil {
                guard let held = lock.heldFileMetadata else { return nil }
                try clearPreviousNonceReservationLocked(record.handle, held: held)
            }
            return .init(fileURL: url, lock: lock)
        } catch {
            return nil
        }
    }

    func operationLockStatusLocked(
        handle: RequestHandle
    ) -> OperationLockStatus {
        let primary = operationLockStatusLocked(at: operationLockURL(handle))
        guard primary == .unlocked else { return primary }
        return operationLockStatusLocked(at: nonceOwnerURL(handle))
    }

    func operationLockStatusLocked(at url: URL) -> OperationLockStatus {
        switch regularFileStatusLocked(at: url) {
        case .missing:
            return .unlocked
        case .regular:
            break
        case .unsafe:
            return .unsafe
        case .unavailable:
            return .unavailable
        }
        let lock = CrossProcessFileLock(fileURL: url, directoryBoundary: directoryBoundary)
        do {
            guard try lock.tryAcquireExisting() else { return .held }
            lock.release()
            return .unlocked
        } catch {
            return .unavailable
        }
    }

    @discardableResult
    func removeOperationLockLocked(handle: RequestHandle) -> Bool {
        removeOperationLockLocked(at: operationLockURL(handle))
    }

    @discardableResult
    func removeOperationLockLocked(at url: URL) -> Bool {
        guard case .unlocked = operationLockStatusLocked(at: url) else { return false }
        switch regularFileStatusLocked(at: url) {
        case .missing: return true
        case .unsafe, .unavailable: return false
        case .regular:
            do {
                try io.removeItem(url)
                return true
            } catch { return false }
        }
    }

    func readProfileDataLocked(at url: URL) -> ProfileDataRead {
        switch io.readSnapshot(url, ExtensionRequestProfile.maximumProfileBytes) {
        case .missing:
            return .missing
        case .data(let data):
            guard !data.isEmpty, data.count <= ExtensionRequestProfile.maximumProfileBytes else {
                return .corrupt
            }
            return .data(data)
        case .unsafe, .tooLarge:
            return .corrupt
        case .changed, .unavailable:
            return .unavailable
        }
    }

    func synchronizeProfileLocked(_ profileIdentifier: UUID?) -> Bool {
        let url = profileURL(profileIdentifier)
        return synchronizeFileLocked(at: url)
    }

    struct EthereumNonceKey: Codable, Equatable {
        let chainID: Int
        let address: Data
        let nonce: Data

        var isValid: Bool { chainID > 0 && address.count == 20 && nonce.count == 32 }
    }

    struct NonceLockIdentity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let processID: Int32
        let processInstance: UUID
        let processStart: Date?
        let bootSession: UUID?

        private static let instance = UUID()
        private static let start = AmbientRuntimeIdentity.processStartDate(processIdentifier: getpid())
        private static let boot: UUID? = {
            var bytes = [CChar](repeating: 0, count: 64)
            var count = bytes.count
            guard sysctlbyname("kern.bootsessionuuid", &bytes, &count, nil, 0) == 0,
                  let end = bytes.firstIndex(of: 0) else { return nil }
            return UUID(uuidString: String(decoding: bytes[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }()

        init(_ metadata: FileDescriptorMetadata) {
            device = metadata.device
            inode = metadata.inode
            processID = getpid()
            processInstance = Self.instance
            processStart = Self.start
            bootSession = Self.boot
        }

        func matches(_ metadata: FileDescriptorMetadata) -> Bool {
            metadata.isRegular && metadata.device == device && metadata.inode == inode
        }

        var processHasExited: Bool {
            if let bootSession, let boot = Self.boot, bootSession != boot { return true }
            if processID == getpid() { return processInstance != Self.instance }
            if Darwin.kill(processID, 0) == -1, errno == ESRCH { return true }
#if os(macOS)
            if let processStart, let current = AmbientRuntimeIdentity.processStartDate(processIdentifier: processID) {
                return !AmbientRuntimeIdentity.matchesProcessStart(processStart, current)
            }
#endif
            return false
        }
    }

    private func nonceOwnerURL(_ handle: RequestHandle) -> URL {
        operationLockDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent(Self.nonceOwnerPrefix + operationLockURL(handle).lastPathComponent)
    }

    private func namesLock(_ url: URL, _ identity: NonceLockIdentity) -> Bool {
        var metadata = stat()
        return Darwin.lstat(url.path, &metadata) == 0 && identity.matches(FileDescriptorMetadata(metadata))
    }

    func nonceOwnerNamesMatchLocked(_ handle: RequestHandle) -> Bool {
        var primary = stat()
        var alias = stat()
        guard Darwin.lstat(operationLockURL(handle).path, &primary) == 0,
              Darwin.lstat(nonceOwnerURL(handle).path, &alias) == 0 else { return false }
        return primary.st_dev == alias.st_dev && primary.st_ino == alias.st_ino && FileDescriptorMetadata(primary).isRegular
    }

    func nonceOwnerStatusLocked(handle: RequestHandle, identity: NonceLockIdentity) -> OperationLockStatus {
        for url in [operationLockURL(handle), nonceOwnerURL(handle)] where namesLock(url, identity) {
            let lock = CrossProcessFileLock(fileURL: url, directoryBoundary: directoryBoundary)
            do {
                if try lock.tryAcquireExisting() {
                    defer { lock.release() }
                    if let metadata = lock.heldFileMetadata, identity.matches(metadata) { return .unlocked }
                } else if namesLock(url, identity) {
                    return .held
                }
            } catch { continue }
        }
        return identity.processHasExited ? .unlocked : .unavailable
    }

    private func retainNonceOwnerLocked(_ identity: NonceLockIdentity, handle: RequestHandle) throws {
        let primary = operationLockURL(handle)
        let alias = nonceOwnerURL(handle)
        guard namesLock(primary, identity) else { throw CocoaError(.fileReadUnknown) }
        if !namesLock(alias, identity) {
            if case .regular = regularFileStatusLocked(at: alias) {
                guard operationLockStatusLocked(at: alias) == .unlocked else { throw CocoaError(.fileReadUnknown) }
                try io.removeItem(alias)
            }
            guard Darwin.link(primary.path, alias.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        guard namesLock(alias, identity) else { throw CocoaError(.fileReadUnknown) }
    }

    private static func isOperationLockName(_ name: String) -> Bool {
        guard name.hasSuffix(".lock") else { return false }
        let stem = name.dropLast(5)
        guard stem.count > 37, stem.dropLast(36).last == "-",
              RequestToken(rawValue: String(stem.suffix(36))) != nil else { return false }
        let profile = String(stem.dropLast(37))
        return profile == "default" || UUID(uuidString: profile)?.uuidString.lowercased() == profile
    }

    private func nonceOwnerLinksLocked() throws -> [URL] {
        guard let rootURL else { throw CocoaError(.fileReadUnknown) }
        let prefix = Self.nonceOwnerPrefix
        return try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil).filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(prefix) && Self.isOperationLockName(String(name.dropFirst(prefix.count)))
        }
    }

    func observedHeldOperationLockNamesLocked() throws -> Set<String> {
        let primary: [URL]
        switch directoryStatus(at: operationLockDirectoryURL) {
        case .directory:
            primary = try fileManager.contentsOfDirectory(at: operationLockDirectoryURL, includingPropertiesForKeys: nil)
                .filter { Self.isOperationLockName($0.lastPathComponent) }
        case .missing: primary = []
        case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
        }
        let aliases = try nonceOwnerLinksLocked()
        var held = Set<String>()
        for url in primary + aliases {
            switch operationLockStatusLocked(at: url) {
            case .held:
                let name = url.lastPathComponent
                held.insert(name.hasPrefix(Self.nonceOwnerPrefix) ? String(name.dropFirst(Self.nonceOwnerPrefix.count)) : name)
            case .unlocked: break
            case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
            }
        }
        return held
    }

    struct EthereumBroadcastSettlement: Codable, Equatable, Sendable {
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

    struct EthereumNonceEvidence: Codable, Equatable {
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

        let key: EthereumNonceKey
        let requestID: Int
        let token: RequestToken
        let profileIdentifier: UUID?
        let claimID: UUID
        let enqueueAttempt: String
        let requestFingerprint: Data
        let responseOwnerDigest: Data
        let lockIdentity: NonceLockIdentity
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

        var activeLock: NonceLockIdentity? { phase == .reserved || phase == .broadcasting ? lockIdentity : nil }
        var reachedCheckpoint: Bool { transactionHash != nil }

        func completedReceipt(_ data: Data) -> EthereumReceipt? {
            guard let hash = transactionHash,
                  let response = ExtensionRequestProfileCodec.decodeResponseData(data, id: requestID),
                  response.approvalCommitted, !response.authorizationFailure, response.provider == .ethereum,
                  response.name == SafariRequest.Ethereum.Method.signTransaction.rawValue else { return nil }
            switch response.payload {
            case .result(.string(let result)):
                return phase == .accepted && WalletEncoding.hexData(result) == hash ? .stored(data) : nil
            case .error(let error):
                if phase == .rejected, let rejectionResponse,
                   EthereumBroadcastSettlement.matchesRejection(data, journal: rejectionResponse, fullDigest: fullRejectionDigest) {
                    return .stored(data)
                }
                if EthereumBroadcastSettlement.verifiesUnknown(error, hash: hash, encoded: data, digest: unknownResponseDigest) {
                    return .stored(data)
                }
                // Recovery may have published the hash-only checkpoint after the full response write failed.
                if (phase == .broadcasting || phase == .retained),
                   EthereumBroadcastSettlement.isCheckpointResponse(error, hash: hash) {
                    return .journal(outcome)
                }
                return nil
            default: return nil
            }
        }

        func belongsToAttempt(_ attempt: String, in profile: UUID?) -> Bool {
            profileIdentifier == profile && enqueueAttempt == attempt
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
                rejectionResponse.flatMap { EthereumBroadcastSettlement.rejection($0, id: requestID) } != nil
        }

        func matches(_ settlement: EthereumBroadcastSettlement) -> Bool {
            claimID == settlement.claimID && transactionHash == settlement.transactionHash && admissionDeadline == settlement.admissionDeadline
        }

        mutating func apply(_ settlement: EthereumBroadcastSettlement, at uptime: TimeInterval) -> Bool {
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

    struct RetiredNonceIssuance: Codable {
        let generation: UInt64
        let deadline: Date
    }

    struct EthereumNonceIndex: Codable {
        let recoveryEpoch: UUID
        var issuanceEpoch: UUID
        var issuanceGeneration: UInt64 = 0
        var retiredIssuance: [RetiredNonceIssuance] = []
        var prunedAdmissionDeadline: Date?
        var reservations: [EthereumNonceEvidence]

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

        func reservation(for handle: RequestHandle) -> EthereumNonceEvidence? {
            reservations.first { $0.owner == handle }
        }

        func reservation(for attempt: String, in profile: UUID?) -> EthereumNonceEvidence? {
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

        func canReserve(_ reservation: EthereumNonceEvidence, alongside entries: [EthereumNonceEvidence]) -> Bool {
            let indexMetadata = 1_024 + (retiredIssuance.count + 1) * 256
            var needed = indexMetadata + reservation.settlementByteBudget
            for entry in entries {
                needed += entry.settlementByteBudget
            }
            return needed <= ExtensionRequestStoreFiles.maximumNonceIndexBytes
        }
    }

    struct ReceiptRetention: Codable, Equatable, Sendable {
        let admissionDeadline: Date
        var protectedAtUptime: TimeInterval?

        mutating func isExpired(at now: Date, uptime: () throws -> TimeInterval) rethrows -> Bool {
            guard var start = protectedAtUptime else { return now >= ExtensionRequestStoreFiles.responseRecoveryDeadline(admissionDeadline) }
            let elapsed = ExtensionRequestStoreFiles.elapsedNonceTime(since: &start, at: try uptime())
            protectedAtUptime = start
            return ExtensionRequestStoreFiles.responseRecoveryExpired(admissionDeadline, elapsed: elapsed, now: now)
        }
    }

    private struct EthereumNonceQuarantine: Codable, Equatable {
        let recoveryEpoch: UUID
        var nonceQuarantineStartUptime: TimeInterval
        var waitingForPriorOwners: Bool
    }

    enum EthereumNonceOperation {
        case reserve(key: EthereumNonceKey, automatic: Bool, attempt: String, fingerprint: Data, responseOwnerDigest: Data,
                     admissionDeadline: Date, authority: RequestAuthorityVersion, lockFile: NonceLockIdentity)
        case notSubmitted(transactionHash: String, fingerprint: Data, response: Data)
        case checkpoint(transactionHash: String), settle(EthereumBroadcastSettlement, fingerprint: Data), observeReleasedOwner
        case publishedUnknown(hash: String, digest: Data, fingerprint: Data)
    }

    static let ethereumNonceHorizon = ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew + ExtensionBridge.executionLifetime

    static func responseRecoveryDeadline(_ admissionDeadline: Date) -> Date {
        admissionDeadline.addingTimeInterval(ExtensionBridge.responseExpiry)
    }

    private static func elapsedNonceTime(since start: inout TimeInterval, at uptime: TimeInterval) -> TimeInterval {
        if uptime < start { start = 0 }
        return uptime - start
    }

    func nonceUptime() throws -> TimeInterval {
        let uptime = systemUptime()
        guard uptime.isFinite, uptime >= 0 else { throw CocoaError(.fileReadUnknown) }
        return uptime
    }

    // The shared container directory outlives the journals and per-request lock names inside it.
    func nonceBroadcastLock(exclusive: Bool) throws -> FileHandle? {
        guard let directoryBoundary else { throw CocoaError(.fileNoSuchFile) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (exclusive ? O_EXLOCK : O_SHLOCK)
        while true {
            let fd = Darwin.open(directoryBoundary.path, flags)
            if fd >= 0 { return FileHandle(fileDescriptor: fd, closeOnDealloc: true) }
            let code = errno
            if code == EWOULDBLOCK { return nil }
            if code != EINTR { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
    }

    private func requireExpiredNonceQuarantine(at url: URL, read: NonceIndexRead,
                                               handle: RequestHandle?, publish: (Data) throws -> Void) throws -> UUID {
        if case .missing = read.snapshot {
            guard case .missing = regularFileStatusLocked(at: url) else { throw CocoaError(.fileReadCorruptFile) }
        } else {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.referenceCount] as? Int == 1 else { throw CocoaError(.fileReadCorruptFile) }
        }
        let stored = read.quarantine
        let primary = try fileManager.contentsOfDirectory(at: operationLockDirectoryURL, includingPropertiesForKeys: nil)
            .filter { Self.isOperationLockName($0.lastPathComponent) }
        let locks = try primary + nonceOwnerLinksLocked()
        let broadcasterActive = try nonceBroadcastLock(exclusive: true) == nil
        let ownersReleased = !broadcasterActive && locks.allSatisfy { $0 == handle.map(operationLockURL) || $0 == handle.map(nonceOwnerURL) ||
            operationLockStatusLocked(at: $0) == .unlocked }
        let uptime = try nonceUptime()
        var quarantine = stored ?? EthereumNonceQuarantine(recoveryEpoch: UUID(), nonceQuarantineStartUptime: uptime, waitingForPriorOwners: !ownersReleased)
        if broadcasterActive {
            quarantine.waitingForPriorOwners = true
        } else if quarantine.waitingForPriorOwners, ownersReleased {
            quarantine.nonceQuarantineStartUptime = uptime
            quarantine.waitingForPriorOwners = false
        }
        let elapsed = Self.elapsedNonceTime(since: &quarantine.nonceQuarantineStartUptime, at: uptime)
        if stored != quarantine {
            try publish(ExtensionRequestProfileCodec.encode(quarantine))
        }
        guard ownersReleased, elapsed >= Self.ethereumNonceHorizon else { throw CocoaError(.fileReadCorruptFile) }
        return quarantine.recoveryEpoch
    }

    func updateEthereumNonceLocked(_ operation: EthereumNonceOperation, handle: RequestHandle, claimID: UUID,
                                   failureRecovery: WriteFailureRecovery = .none) throws -> Bool {
        try updateNonceIndexLocked(for: (operation, handle, claimID), failureRecovery: failureRecovery)
    }

    func maintainEthereumNoncesLocked() {
        _ = try? updateNonceIndexLocked(for: nil, failureRecovery: .readBack)
        guard let aliases = try? nonceOwnerLinksLocked(), !aliases.isEmpty, let url = nonceIndexURL,
              let index = try? readNonceIndexLocked(url).index else { return }
        let active = Set(index.reservations.filter { $0.phase == .reserved || $0.phase == .broadcasting }
            .map { nonceOwnerURL($0.owner).lastPathComponent })
        for alias in aliases where !active.contains(alias.lastPathComponent) { removeOperationLockLocked(at: alias) }
    }

    func settleVerifiedBroadcastLocked(_ settlement: EthereumBroadcastSettlement, handle: RequestHandle, fingerprint: Data) throws -> Bool {
        guard let url = nonceIndexURL else { throw CocoaError(.fileReadUnknown) }
        let read = try readNonceIndexLocked(url)
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        guard let position = index.reservations.firstIndex(where: { $0.owner == handle }) else { return false }
        let entry = index.reservations[position]
        guard entry.requestFingerprint == fingerprint, entry.matches(settlement) else { return false }
        let uptime = try nonceUptime()
        guard index.reservations[position].apply(settlement, at: uptime) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if index.reservations[position] != entry {
            try publishNonceIndexLocked(index, at: url, replacing: read)
        }
        return true
    }

    private func publishNonceIndexLocked(_ index: EthereumNonceIndex, at url: URL, replacing read: NonceIndexRead) throws {
        let data = try ExtensionRequestProfileCodec.encode(index)
        guard data.count <= Self.maximumNonceIndexBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try publishNonceDataLocked(data, at: url, replacing: read, failureRecovery: .readBack)
    }

    private static let maximumNonceIndexBytes = 2 * 1_024 * 1_024

    private struct PendingNoncePublication: Codable {
        // An empty digest records a verified missing file. Nil leaves the previous state untrusted.
        let previousDigest: Data?
        let nextDigest: Data
        let previousWitness: Data?

        var isValid: Bool {
            nextDigest.count == SHA256.Digest.byteCount &&
                (previousDigest.map { $0.isEmpty || $0.count == SHA256.Digest.byteCount } ?? true) &&
                (previousWitness.map { $0.count <= SHA256.Digest.byteCount } ?? true)
        }
    }

    private static let maximumNonceMarkerBytes = 512

    private struct NonceIndexRead {
        let snapshot: RegularFileSnapshotReader.Result
        let digest: Data?
        let witness: Data?
        let verified: Bool
        let needsSeal: Bool

        var quarantine: EthereumNonceQuarantine? {
            guard verified, case .data(let data) = snapshot,
                  let marker = try? PropertyListDecoder().decode(EthereumNonceQuarantine.self, from: data),
                  marker.nonceQuarantineStartUptime.isFinite, marker.nonceQuarantineStartUptime >= 0 else { return nil }
            return marker
        }

        var index: EthereumNonceIndex? {
            guard verified, case .data(let data) = snapshot, data.count <= ExtensionRequestStoreFiles.maximumNonceIndexBytes,
                  let index = try? PropertyListDecoder().decode(EthereumNonceIndex.self, from: data),
                  index.hasValidIssuanceHistory, index.hasValidReservations else { return nil }
            return index
        }
    }

    private func readNonceWitnessLocked(_ url: URL) throws -> Data? {
        switch io.readSnapshot(url.deletingPathExtension().appendingPathExtension("used"), SHA256.Digest.byteCount) {
        case .missing: return nil
        case .data(let data): return data
        case .tooLarge: return Data()
        case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
        }
    }

    private func readNonceIndexLocked(_ url: URL, sealPublication: Bool = true) throws -> NonceIndexRead {
        let snapshot = io.readSnapshot(url, Self.maximumNonceIndexBytes)
        let digest: Data?
        switch snapshot {
        case .missing: digest = Data()
        case .data(let data): digest = Data(SHA256.hash(data: data))
        case .tooLarge: digest = nil
        case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
        }
        let verified: Bool
        var needsSeal = false
        let marker = url.deletingPathExtension().appendingPathExtension("sha256")
        var witness = try readNonceWitnessLocked(url)
        switch io.readSnapshot(marker, Self.maximumNonceMarkerBytes) {
        case .missing: verified = snapshot == .missing && witness == nil
        case .data(let bytes):
            let witnessMatches = snapshot == .missing ? witness == nil : digest != nil && witness == digest
            if let digest, digest == bytes, witnessMatches {
                verified = true
            } else if let digest, let pending = try? PropertyListDecoder().decode(PendingNoncePublication.self, from: bytes),
                      pending.isValid {
                needsSeal = !sealPublication
                if digest == pending.nextDigest, witness == pending.previousWitness || witness == digest {
                    if sealPublication {
                        try io.synchronizePublishedFile(url)
                        try writeNonceMarkerLocked(digest, at: url.deletingPathExtension().appendingPathExtension("used"))
                        witness = digest
                    }
                    verified = true
                } else {
                    verified = digest == pending.previousDigest && witness == pending.previousWitness && witnessMatches
                }
                if verified && sealPublication { try writeNonceMarkerLocked(digest, at: marker) }
            } else {
                verified = false
            }
        case .tooLarge: verified = false
        case .unsafe, .changed, .unavailable: throw CocoaError(.fileReadUnknown)
        }
        return NonceIndexRead(snapshot: snapshot, digest: digest, witness: witness, verified: verified, needsSeal: needsSeal)
    }

    private var nonceIndexURL: URL? { rootURL?.appendingPathComponent("ethereum-nonce-reservations.state") }

    func observedNonceJournalLocked() throws -> (data: Data, witnessed: Bool) {
        guard let url = nonceIndexURL else { throw CocoaError(.fileReadUnknown) }
        let read = try readNonceIndexLocked(url, sealPublication: false)
        guard read.index != nil, case .data(let data) = read.snapshot else { throw CocoaError(.fileReadCorruptFile) }
        return (data, read.witness == read.digest)
    }

    private func writeNonceMarkerLocked(_ data: Data, at url: URL) throws {
        do { try io.replace(data, url) }
        catch {
            guard io.readSnapshot(url, Self.maximumNonceMarkerBytes) == .data(data) else { throw error }
            try io.synchronizePublishedFile(url)
        }
    }

    @discardableResult
    private func publishNonceDataLocked(_ data: Data, at url: URL, replacing read: NonceIndexRead,
                                        failureRecovery: WriteFailureRecovery) throws -> Data {
        let marker = url.deletingPathExtension().appendingPathExtension("sha256")
        let nextDigest = Data(SHA256.hash(data: data))
        let pending = PendingNoncePublication(previousDigest: read.verified ? read.digest : nil, nextDigest: nextDigest,
                                             previousWitness: read.witness)
        try writeNonceMarkerLocked(ExtensionRequestProfileCodec.encode(pending), at: marker)
        do { try io.replace(data, url) }
        catch {
            guard failureRecovery == .readBack, io.readSnapshot(url, Self.maximumNonceIndexBytes) == .data(data) else { throw error }
            try io.synchronizePublishedFile(url)
        }
        try writeNonceMarkerLocked(nextDigest, at: url.deletingPathExtension().appendingPathExtension("used"))
        try writeNonceMarkerLocked(nextDigest, at: marker)
        return nextDigest
    }

    private func hasPriorNonceActivityLocked() throws -> Bool {
        if try nonceBroadcastLock(exclusive: true) == nil { return true }
        let locks = try fileManager.contentsOfDirectory(at: operationLockDirectoryURL, includingPropertiesForKeys: nil)
        if locks.contains(where: { Self.isOperationLockName($0.lastPathComponent) }) { return true }
        if try !nonceOwnerLinksLocked().isEmpty { return true }
        let urls = try fileManager.contentsOfDirectory(at: profileDirectoryURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var codec = ExtensionRequestProfileCodec()
        for url in urls {
            guard let identity = profileFileIdentity(for: url) else { continue }
            guard case .data(let data) = readProfileDataLocked(at: url),
                  let profile = codec.decodeProfile(data, expectedIdentifier: identity.identifier, recoverAuthority: true)?.profile else {
                return true
            }
            if profile.state.records.contains(where: { $0.nonceIssuanceGeneration != nil }) { return true }
        }
        return false
    }

    private func issuanceIndexLocked(at url: URL, read: NonceIndexRead, now: @autoclosure () -> Date) throws
        -> (index: EthereumNonceIndex, digest: Data)? {
        var index: EthereumNonceIndex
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
            index = EthereumNonceIndex(epoch: UUID())
        } else {
            return nil
        }
        let data = try ExtensionRequestProfileCodec.encode(index)
        guard data.count <= Self.maximumNonceIndexBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        let digest = try publishNonceDataLocked(data, at: url, replacing: read, failureRecovery: .readBack)
        return (index, digest)
    }

    func ethereumNonceEpochForConfigurationLocked() -> UUID? {
        guard let url = nonceIndexURL else { return nil }
        let marker = url.deletingPathExtension().appendingPathExtension("sha256")
        func fileIdentity() -> FileDescriptorMetadata? {
            var metadata = stat()
            guard Darwin.lstat(url.path, &metadata) == 0 else { return nil }
            return FileDescriptorMetadata(metadata)
        }
        let identity = fileIdentity()
        if case .data(let digest) = io.readSnapshot(marker, SHA256.Digest.byteCount),
           let cached = cachedNonceEpoch.withLock({ $0 }), cached.digest == digest, cached.file == identity,
           io.readSnapshot(url.deletingPathExtension().appendingPathExtension("used"), SHA256.Digest.byteCount) == .data(digest),
           cached.recoveryDeadline.map({ clock() >= $0 }) != false { return cached.epoch }
        guard let read = try? readNonceIndexLocked(url) else { return nil }
        let epoch: UUID
        let deadline: Date?
        let digest: Data
        let issued: (index: EthereumNonceIndex, digest: Data)?
        do { issued = try issuanceIndexLocked(at: url, read: read, now: clock()) }
        catch { return nil }
        if let issued {
            epoch = issued.index.issuanceEpoch
            deadline = issued.index.prunedAdmissionDeadline.map(Self.responseRecoveryDeadline)
            digest = issued.digest
        } else {
            var current = read
            if current.quarantine == nil {
                _ = try? updateNonceIndexLocked(for: nil, failureRecovery: .readBack, recoveryRead: current)
                guard let refreshed = try? readNonceIndexLocked(url) else { return nil }
                current = refreshed
            }
            guard let quarantine = current.quarantine, let verifiedDigest = current.digest else { return nil }
            epoch = quarantine.recoveryEpoch
            deadline = nil
            digest = verifiedDigest
        }
        if let identity, identity == fileIdentity() {
            cachedNonceEpoch.withLock { $0 = (digest, identity, epoch, deadline) }
        }
        return epoch
    }

    private func clearPreviousNonceReservationLocked(_ handle: RequestHandle, held: FileDescriptorMetadata) throws {
        guard let url = nonceIndexURL else { throw CocoaError(.fileReadUnknown) }
        let read = try readNonceIndexLocked(url)
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        guard let position = index.reservations.firstIndex(where: { $0.owner == handle }) else { return }
        let prior = index.reservations[position]
        guard prior.phase == .reserved, prior.lockIdentity.matches(held) ||
                nonceOwnerStatusLocked(handle: handle, identity: prior.lockIdentity) == .unlocked
        else { throw CocoaError(.fileReadCorruptFile) }
        index.reservations.remove(at: position)
        try publishNonceDataLocked(ExtensionRequestProfileCodec.encode(index), at: url, replacing: read, failureRecovery: .readBack)
    }

    func recoveryNonceIndexLocked(at now: Date) -> EthereumNonceIndex? {
        guard let url = nonceIndexURL, let read = try? readNonceIndexLocked(url) else { return nil }
        do {
            if let issued = try issuanceIndexLocked(at: url, read: read, now: now) { return issued.index }
            guard try updateNonceIndexLocked(for: nil, failureRecovery: .readBack, recoveryRead: read) else { return nil }
            return try readNonceIndexLocked(url).index
        } catch { return nil }
    }

    enum EthereumReceipt {
        case journal(EthereumNonceEvidence.Outcome), stored(Data), unknown(useCheckpoint: Bool)
    }

    enum EthereumRecovery {
        enum CheckpointDelivery { case pending, unavailable, ready }

        case missing, pending, deferred(withoutEvidence: Bool)
        case expired(EthereumReceipt, retention: ReceiptRetention)
        case undispatched(hash: String), releasedBroadcast(EthereumReceipt)
        case checkpoint(claimID: UUID, outcome: EthereumNonceEvidence.Outcome, delivery: CheckpointDelivery)
        case terminal(EthereumReceipt, retention: ReceiptRetention?)
    }

    func ethereumRecoveryLocked(handle: RequestHandle, record: ExtensionRequestProfile.Record?, snapshot: EthereumNonceIndex,
                                now: Date, interrupting: Bool = false, observeOwner: (Bool) -> Void = { _ in }) throws -> EthereumRecovery {
        let entry = snapshot.reservation(for: handle)
        func ownerStatus() -> OperationLockStatus {
            let lock = entry?.activeLock
            let status = lock.map { nonceOwnerStatusLocked(handle: handle, identity: $0) } ?? operationLockStatusLocked(handle: handle)
            observeOwner(status == .unlocked)
            return status
        }
        func terminal(_ receipt: EthereumReceipt, retention: ReceiptRetention?) throws -> EthereumRecovery {
            guard var retention else { return .terminal(receipt, retention: nil) }
            if try retention.isExpired(at: now, uptime: nonceUptime) {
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
                if let lock = reservation.activeLock, nonceOwnerStatusLocked(handle: reservation.owner, identity: lock) != .unlocked {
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

        var receipt = EthereumReceipt.journal(entry.outcome)
        var preparedHash: String?
        if let record {
            guard entry.requestFingerprint == record.requestFingerprint, entry.enqueueAttempt == record.enqueueAttempt,
                  entry.responseOwnerDigest == (try record.responseOwner.journalDigest(configurationKey: record.configurationKey))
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

    func ethereumResponseLocked(handle: RequestHandle, ownerDigest: Data, matching record: ExtensionRequestProfile.Record? = nil) throws -> EthereumRecovery {
        guard let url = nonceIndexURL else { throw CocoaError(.fileReadUnknown) }
        var read = try readNonceIndexLocked(url, sealPublication: false)
        if read.verified, read.snapshot == .missing {
            guard try nonceBroadcastLock(exclusive: true) != nil else { throw CocoaError(.fileLocking) }
            return .missing
        }
        guard var index = read.index else { throw CocoaError(.fileReadCorruptFile) }
        let position = index.reservations.firstIndex { $0.owner == handle }
        let entry = position.map { index.reservations[$0] }
        guard entry.map({ $0.responseOwnerDigest == ownerDigest }) != false else { return .missing }
        let decision = try ethereumRecoveryLocked(handle: handle, record: record, snapshot: index, now: clock())
        switch decision {
        case .missing, .pending, .deferred, .checkpoint(_, _, .pending), .checkpoint(_, _, .unavailable): return decision
        default: break
        }

        do {
            if read.needsSeal {
                let sealed = try readNonceIndexLocked(url)
                guard sealed.verified, sealed.digest == read.digest else { throw CocoaError(.fileReadCorruptFile) }
                read = sealed
            }
            if let position {
                let original = index.reservations[position]
                if case .releasedBroadcast(let receipt) = decision {
                    index.reservations[position].phase = .retained
                    index.reservations[position].protectedAtUptime = try nonceUptime()
                    try publishNonceIndexLocked(index, at: url, replacing: read)
                    return .terminal(receipt, retention: index.reservations[position].receiptRetention)
                }
                if original.receiptRetention != nil {
                    let uptime = try nonceUptime()
                    _ = Self.elapsedNonceTime(since: &index.reservations[position].protectedAtUptime, at: uptime)
                    if case .expired = decision, operationLockStatusLocked(handle: handle) == .unlocked,
                       prunableNonceOwnersLocked([index.reservations[position]], at: uptime).contains(handle) {
                        index.reservations.remove(at: position)
                        index.prunedAdmissionDeadline = max(index.prunedAdmissionDeadline ?? original.admissionDeadline, original.admissionDeadline)
                        try publishNonceIndexLocked(index, at: url, replacing: read)
                        removeOperationLockLocked(at: nonceOwnerURL(handle))
                        return decision
                    }
                    if index.reservations[position].protectedAtUptime != original.protectedAtUptime {
                        try publishNonceIndexLocked(index, at: url, replacing: read)
                        return decision
                    }
                }
            }
        } catch {
            guard let entry, case .uncertain(let hash) = entry.outcome else { throw error }
            let observed = try readNonceIndexLocked(url, sealPublication: false)
            guard let current = observed.index?.reservations.first(where: { $0.owner == handle }),
                  current.responseOwnerDigest == ownerDigest, current.claimID == entry.claimID,
                  current.requestFingerprint == entry.requestFingerprint, case .uncertain(hash) = current.outcome,
                  current.phase == .retained || nonceOwnerStatusLocked(handle: handle, identity: current.lockIdentity) == .unlocked,
                  synchronizeFileLocked(at: url) else { throw error }
            var retention = current.receiptRetention
            if try retention?.isExpired(at: clock(), uptime: nonceUptime) == true, let retention {
                return .expired(.journal(current.outcome), retention: retention)
            }
            return .terminal(.journal(current.outcome), retention: retention)
        }
        guard synchronizeFileLocked(at: url) else { throw CocoaError(.fileReadUnknown) }
        return decision
    }

    private func reconcileSettlementsLocked(_ candidates: [Int], in entries: inout [EthereumNonceEvidence], at uptime: TimeInterval) {
        for (identifier, indices) in Dictionary(grouping: candidates, by: { entries[$0].profileIdentifier }) {
            var codec = ExtensionRequestProfileCodec()
            guard case .data(let data) = readProfileDataLocked(at: profileURL(identifier)),
                  let profile = codec.decodeProfile(data, expectedIdentifier: identifier, recoverAuthority: false)?.profile else { continue }
            let records = profile.state.records.filter { $0.pendingEthereumSettlement != nil }
            guard !records.isEmpty, synchronizeProfileLocked(identifier) else { continue }
            for index in indices {
                let entry = entries[index]
                guard let record = records.first(where: { $0.handle == entry.owner && $0.requestFingerprint == entry.requestFingerprint }),
                      let receipt = record.pendingEthereumSettlement else { continue }
                let receivedAt = receipt.protectedAtUptime <= uptime ? receipt.protectedAtUptime : 0
                _ = entries[index].apply(receipt.settlement, at: max(entry.protectedAtUptime, receivedAt))
            }
        }
    }

    func clearPublishedSettlementsLocked(in profile: inout ExtensionRequestProfile) -> Bool {
        let pending = profile.state.records.indices.filter { profile.state.records[$0].pendingEthereumSettlement != nil }
        guard !pending.isEmpty, let url = nonceIndexURL,
              (try? updateNonceIndexLocked(for: nil, failureRecovery: .readBack,
                pendingOwners: Set(pending.map { profile.state.records[$0].handle }))) != nil,
              let journal = try? readNonceIndexLocked(url).index else { return false }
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
                    guard let uptime = try? nonceUptime() else { return false }
                    let previousStart = receipt.protectedAtUptime
                    let elapsed = Self.elapsedNonceTime(since: &receipt.protectedAtUptime, at: uptime)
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
        guard !removable.isEmpty, synchronizeFileLocked(at: url) else { return timerChanged }
        for index in removable { profile.state.records[index].pendingEthereumSettlement = nil }
        return true
    }

    private static func responseRecoveryExpired(_ admissionDeadline: Date, elapsed: TimeInterval, now: Date) -> Bool {
        now >= responseRecoveryDeadline(admissionDeadline) && elapsed >= ExtensionBridge.responseExpiry
    }

    func recoveredReceiptExpiredLocked(_ retention: inout ReceiptRetention, record: ExtensionRequestProfile.Record, now: Date) throws -> Bool {
        let wallExpired = now >= Self.responseRecoveryDeadline(retention.admissionDeadline)
        guard var start = retention.protectedAtUptime else { return wallExpired }
        let uptime = try nonceUptime()
        if wallExpired || uptime < start, let url = nonceIndexURL, let read = try? readNonceIndexLocked(url), var index = read.index {
            if let position = index.reservations.firstIndex(where: { $0.owner == record.handle }) {
                let entry = index.reservations[position]
                if entry.requestFingerprint == record.requestFingerprint, let current = entry.receiptRetention,
                   current.admissionDeadline == retention.admissionDeadline, let protected = current.protectedAtUptime {
                    start = protected
                    if uptime < protected {
                        index.reservations[position].protectedAtUptime = 0
                        try publishNonceIndexLocked(index, at: url, replacing: read)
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

    private func prunableNonceOwnersLocked(_ expired: [EthereumNonceEvidence], at uptime: TimeInterval) -> Set<RequestHandle> {
        let now = clock()
        let candidates = expired.filter {
            $0.phase == .reserved || Self.responseRecoveryExpired($0.admissionDeadline, elapsed: uptime - $0.protectedAtUptime, now: now)
        }
        var removable = Set<RequestHandle>()
        for (identifier, entries) in Dictionary(grouping: candidates, by: \.profileIdentifier) {
            let read = readProfileDataLocked(at: profileURL(identifier))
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
            if !prunable.isEmpty, synchronizeProfileLocked(identifier) {
                removable.formUnion(prunable)
            }
        }
        return removable
    }

    private func updateNonceIndexLocked(
        for request: (operation: EthereumNonceOperation, handle: RequestHandle, claimID: UUID)?,
        failureRecovery: WriteFailureRecovery,
        recoveryRead: NonceIndexRead? = nil,
        pendingOwners: Set<RequestHandle> = []
    ) throws -> Bool {
        guard let url = nonceIndexURL else { throw CocoaError(.fileReadUnknown) }
        let read = try recoveryRead ?? readNonceIndexLocked(url)
        let snapshot = read.snapshot
        let verified = read.verified
        let maximumBytes = Self.maximumNonceIndexBytes
        func publish(_ data: Data) throws {
            try publishNonceDataLocked(data, at: url, replacing: read, failureRecovery: failureRecovery)
        }
        func requireExpiredQuarantine() throws -> UUID {
            try requireExpiredNonceQuarantine(at: url, read: read, handle: request?.handle, publish: publish)
        }
        if request == nil, recoveryRead == nil, verified, snapshot == .missing, read.witness == nil { return false }
        let storedIndex = read.index
        var index = try storedIndex ?? EthereumNonceIndex(epoch: requireExpiredQuarantine())
        let original = index.reservations

        let contestedKey: EthereumNonceKey?
        if case .reserve(let key, _, _, _, _, _, _, _)? = request?.operation { contestedKey = key }
        else { contestedKey = nil }
        var candidates = [Int]()
        var expired = [Int]()
        var holdsToRenew = [Int]()
        let scanStartedAt = try nonceUptime()
        var entries = original.enumerated().map { position, entry in
            var entry = entry
            if entry.phase == .broadcasting {
                if nonceOwnerStatusLocked(handle: entry.owner, identity: entry.lockIdentity) == .unlocked {
                    entry.phase = .retained
                    holdsToRenew.append(position)
                    candidates.append(position)
                }
                return entry
            }
            if (entry.phase == .retained && (request == nil || entry.key == contestedKey)) || pendingOwners.contains(entry.owner) {
                candidates.append(position)
            }
            let elapsed = Self.elapsedNonceTime(since: &entry.protectedAtUptime, at: scanStartedAt)
            if elapsed >= Self.ethereumNonceHorizon {
                let owner = entry.phase == .reserved ? nonceOwnerStatusLocked(handle: entry.owner, identity: entry.lockIdentity)
                    : operationLockStatusLocked(handle: entry.owner)
                if owner == .unlocked {
                    expired.append(position)
                } else {
                    holdsToRenew.append(position)
                }
            }
            return entry
        }
        let ownersCheckedAt = try nonceUptime()
        for position in holdsToRenew { entries[position].protectedAtUptime = ownersCheckedAt }
        reconcileSettlementsLocked(candidates, in: &entries, at: ownersCheckedAt)
        if !expired.isEmpty {
            let expiredEntries = expired.map { entries[$0] }
            let removable = prunableNonceOwnersLocked(expiredEntries, at: ownersCheckedAt)
            for entry in expiredEntries where removable.contains(entry.owner) && entry.phase != .reserved {
                index.prunedAdmissionDeadline = max(index.prunedAdmissionDeadline ?? entry.admissionDeadline, entry.admissionDeadline)
            }
            entries.removeAll { removable.contains($0.owner) }
        }

        let accepted: Bool
        var capacityExceeded = false
        if let (operation, handle, claimID) = request {
            switch operation {
            case .reserve(let key, let automatic, let attempt, let fingerprint, let responseOwnerDigest, let admissionDeadline, let authority, let lockFile):
                guard authority.ethereumNonceEpoch == ExtensionRequestProfile.ethereumNonceStamp(index.recoveryEpoch, context: authority.context)
                else { throw CocoaError(.fileReadCorruptFile) }
                let conflict = try entries.contains { entry in
                    if entry.owner == handle { return entry.phase != .reserved || entry.requestFingerprint != fingerprint }
                    let sameAttempt = entry.belongsToAttempt(attempt, in: handle.profileIdentifier)
                    if sameAttempt, entry.phase != .reserved || entry.requestFingerprint != fingerprint { return true }
                    guard sameAttempt || entry.key == key, entry.phase != .rejected else { return false }
                    if entry.phase == .broadcasting { return true }
                    if automatic, entry.phase != .reserved, ownersCheckedAt - entry.protectedAtUptime < Self.ethereumNonceHorizon { return true }
                    let owner = entry.phase == .reserved ? nonceOwnerStatusLocked(handle: entry.owner, identity: entry.lockIdentity)
                        : operationLockStatusLocked(handle: entry.owner)
                    switch owner {
                    case .held: return true
                    case .unlocked: return false
                    case .unsafe, .unavailable: throw CocoaError(.fileReadUnknown)
                    }
                }
                if !conflict {
                    let reservation = EthereumNonceEvidence(key: key, requestID: handle.id, token: handle.token,
                        profileIdentifier: handle.profileIdentifier, claimID: claimID, enqueueAttempt: attempt, requestFingerprint: fingerprint,
                        responseOwnerDigest: responseOwnerDigest, lockIdentity: lockFile, admissionDeadline: admissionDeadline,
                        phase: .reserved, protectedAtUptime: ownersCheckedAt)
                    let remaining = entries.filter { $0.owner != handle && !$0.belongsToAttempt(attempt, in: handle.profileIdentifier) }
                    if index.canReserve(reservation, alongside: remaining) {
                        try retainNonceOwnerLocked(lockFile, handle: handle)
                        entries = remaining
                        entries.append(reservation)
                    } else {
                        capacityExceeded = true
                    }
                }
                accepted = !conflict && !capacityExceeded
            case .notSubmitted(let transactionHash, let fingerprint, let response):
                guard let slot = entries.firstIndex(where: { $0.owner == handle && $0.claimID == claimID }),
                      entries[slot].requestFingerprint == fingerprint,
                      let hash = WalletEncoding.hexData(transactionHash), hash.count == 32,
                      EthereumBroadcastSettlement.rejection(response, id: handle.id) != nil else { return false }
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
                          nonceOwnerStatusLocked(handle: handle, identity: entries[index].lockIdentity) == .held,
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
                try io.synchronizePublishedFile(url)
            } else {
                index.reservations = entries
                let data = try ExtensionRequestProfileCodec.encode(index)
                guard data.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
                try publish(data)
                let owners = Set(entries.map(\.owner))
                for entry in original where !owners.contains(entry.owner) { removeOperationLockLocked(at: nonceOwnerURL(entry.owner)) }
            }
        }
        if capacityExceeded { throw CocoaError(.fileWriteOutOfSpace) }
        return accepted
    }

    func readCustomNetworkResetLocked() throws -> CustomNetworkReset? {
        switch io.readSnapshot(customNetworkResetURL, 1_024) {
        case .missing: return .committed(nil)
        case .data(let data):
            return try? PropertyListDecoder().decode(CustomNetworkReset.self, from: data)
        case .tooLarge: return nil
        case .unsafe, .changed, .unavailable:
            throw CustomNetworkRecoveryError.unavailable
        }
    }

    func writeCustomNetworkResetLocked(_ reset: CustomNetworkReset) throws {
        let url = customNetworkResetURL
        switch regularFileStatusLocked(at: url) {
        case .missing, .regular: break
        case .unsafe, .unavailable: throw CustomNetworkRecoveryError.unavailable
        }
        try io.replace(ExtensionRequestProfileCodec.encode(reset), url)
    }

    func readRevocationLedgerDataLocked() -> RevocationLedgerDataRead {
        switch io.readSnapshot(revocationLedgerURL, WalletAuthorityRevocationLedger.maximumEncodedBytes) {
        case .missing: return .missing
        case .data(let data):
            guard data.count <= WalletAuthorityRevocationLedger.maximumEncodedBytes else { return .unavailable }
            return .data(data)
        case .unsafe, .tooLarge, .changed, .unavailable: return .unavailable
        }
    }

    func publishRevocationLedgerDataLocked(_ data: Data) -> Bool {
        guard data.count <= WalletAuthorityRevocationLedger.maximumEncodedBytes else { return false }
        let url = revocationLedgerURL
        switch regularFileStatusLocked(at: url) {
        case .missing, .regular: break
        case .unsafe, .unavailable: return false
        }
        do {
            try io.replace(data, url)
            return true
        } catch {
            guard case .data(let persisted) = readRevocationLedgerDataLocked(),
                  persisted == data else { return false }
            return synchronizeFileLocked(at: url)
        }
    }

    private func synchronizeFileLocked(at url: URL) -> Bool {
        guard case .regular = regularFileStatusLocked(at: url) else { return false }
        do {
            try io.synchronizePublishedFile(url)
            return true
        } catch {
            return false
        }
    }

    func regularFileStatusLocked(at url: URL) -> RegularFileStatus {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else {
                return .unavailable
            }
            return type == .typeRegular ? .regular : .unsafe
        } catch let error as CocoaError where error.code == .fileNoSuchFile ||
            error.code == .fileReadNoSuchFile {
            if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
                return .unsafe
            }
            return .missing
        } catch {
            return .unavailable
        }
    }

    func directoryStatus(at url: URL) -> DirectoryStatus {
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else {
                return .unavailable
            }
            return type == .typeDirectory ? .directory : .unsafe
        } catch let error as CocoaError where error.code == .fileNoSuchFile ||
            error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unavailable
        }
    }

    func prepareDirectoriesLocked() -> Bool {
        guard let rootURL else { return false }
        do {
            try fileManager.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: rootURL.appendingPathComponent(
                    Self.profileDirectoryName,
                    isDirectory: true
                ),
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: rootURL.appendingPathComponent(
                    Self.operationLockDirectoryName,
                    isDirectory: true
                ),
                withIntermediateDirectories: true
            )
            let profileAttributes = try fileManager.attributesOfItem(
                atPath: profileDirectoryURL.path
            )
            let lockAttributes = try fileManager.attributesOfItem(
                atPath: operationLockDirectoryURL.path
            )
            return profileAttributes[.type] as? FileAttributeType == .typeDirectory &&
                lockAttributes[.type] as? FileAttributeType == .typeDirectory
        } catch {
            return false
        }
    }

    func withLock<T>(or fallback: T, _ body: () -> T) -> T {
        do { return try withRequiredLock(body) }
        catch { return fallback }
    }

    func withRequiredLock<T>(_ body: () throws -> T) throws -> T {
        let lock = try acquireRequiredLock()
        defer { lock.release() }
        return try body()
    }

    func withLockIfAvailable<T>(_ body: () throws -> T) rethrows -> T? {
        guard let lock = try? acquireRequiredLock() else { return nil }
        defer { lock.release() }
        return try body()
    }

    private func acquireRequiredLock() throws -> CrossProcessFileLock {
        guard let rootURL, let storeLock else { throw WalletAuthorityRemovalError.unavailable }
        do {
            try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var mutableRootURL = rootURL
            try mutableRootURL.setResourceValues(resourceValues)
            try storeLock.acquire(timeoutNanoseconds: lockTimeout, pollNanoseconds: lockPoll)
            return storeLock
        } catch {
            throw WalletAuthorityRemovalError.unavailable
        }
    }

    func removeOrphanedTemporaryFilesLocked() {
        guard let rootURL, directoryStatus(at: rootURL) == .directory else { return }
        for directory in [rootURL, profileDirectoryURL] {
            guard directoryStatus(at: directory) == .directory,
                  let entries = try? fileManager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil
                  ) else { continue }
            for url in entries where DurableProfilePersistence.isTemporaryFileName(url.lastPathComponent) {
                guard case .regular = regularFileStatusLocked(at: url) else { continue }
                try? io.removeItem(url)
            }
        }
    }

    func profileURL(_ profileIdentifier: UUID?) -> URL {
        let name = profileIdentifier?.uuidString.lowercased() ?? "default"
        return profileDirectoryURL
            .appendingPathComponent(name)
            .appendingPathExtension("state")
    }

    func operationLockURL(_ handle: RequestHandle) -> URL {
        let profile = handle.profileIdentifier?.uuidString.lowercased() ?? "default"
        return operationLockDirectoryURL
            .appendingPathComponent("\(profile)-\(handle.token.rawValue)")
            .appendingPathExtension("lock")
    }

    func profileFileIdentity(for url: URL) -> ProfileFileIdentity? {
        let name = url.lastPathComponent
        if name == "default.state" {
            return .init(identifier: nil)
        }
        guard name.hasSuffix(".state") else { return nil }
        let namespace = String(name.dropLast(".state".count))
        guard let identifier = UUID(uuidString: namespace),
              namespace == identifier.uuidString.lowercased(),
              name == "\(namespace).state" else { return nil }
        return .init(identifier: identifier)
    }

    var profileDirectoryURL: URL {
        rootURL!.appendingPathComponent(Self.profileDirectoryName, isDirectory: true)
    }

    var operationLockDirectoryURL: URL {
        rootURL!.appendingPathComponent(
            Self.operationLockDirectoryName,
            isDirectory: true
        )
    }

    var revocationLedgerURL: URL {
        rootURL!.appendingPathComponent("wallet-authority-revocations.state")
    }

    private var customNetworkResetURL: URL {
        rootURL!.appendingPathComponent("custom-network-reset.state")
    }

    func withExistingStoreLock<Value>(
        unavailable: Value,
        missing: @autoclosure () -> Value,
        busy: Value? = nil,
        withoutProfileDirectory: ((DirectoryStatus) -> Value)? = nil,
        _ operation: () -> Value
    ) -> Value {
        guard let rootURL, let storeLock else { return unavailable }
        func missingStore() -> Value {
            if withoutProfileDirectory != nil, let directoryBoundary, directoryStatus(at: directoryBoundary) != .missing,
               (try? nonceBroadcastLock(exclusive: true)) == nil { return unavailable }
            return missing()
        }
        switch directoryStatus(at: rootURL) {
        case .missing: return missingStore()
        case .directory: break
        case .unsafe, .unavailable: return unavailable
        }
        switch regularFileStatusLocked(at: rootURL.appendingPathComponent("bridge-v9.lock")) {
        case .missing:
            guard directoryStatus(at: profileDirectoryURL) == .missing else { return unavailable }
            if withoutProfileDirectory != nil, let index = nonceIndexURL {
                let base = index.deletingPathExtension()
                let journal = [index, base.appendingPathExtension("sha256"), base.appendingPathExtension("used")]
                guard journal.allSatisfy({ regularFileStatusLocked(at: $0) == .missing }) else { return unavailable }
            }
            return missingStore()
        case .regular: break
        case .unsafe, .unavailable: return unavailable
        }
        do {
            guard try storeLock.tryAcquireExisting() else { return busy ?? unavailable }
        } catch { return unavailable }
        defer { storeLock.release() }
        let status = directoryStatus(at: profileDirectoryURL)
        switch status {
        case .missing: return withoutProfileDirectory?(status) ?? missing()
        case .directory: return operation()
        case .unsafe, .unavailable: return withoutProfileDirectory?(status) ?? unavailable
        }
    }

    func publishProfileDataLocked(
        _ data: Data,
        profileIdentifier: UUID?,
        failureRecovery: WriteFailureRecovery
    ) -> Bool {
        guard prepareDirectoriesLocked() else { return false }
        let url = profileURL(profileIdentifier)
        switch regularFileStatusLocked(at: url) {
        case .missing, .regular: break
        case .unsafe, .unavailable: return false
        }
        do {
            try io.replace(data, url)
            return true
        } catch {
            guard failureRecovery == .readBack,
                  case .data(let persistedData) = readProfileDataLocked(at: url) else {
                return false
            }
            return persistedData == data && synchronizeProfileLocked(profileIdentifier)
        }
    }
}

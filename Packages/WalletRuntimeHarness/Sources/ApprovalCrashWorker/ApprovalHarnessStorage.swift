import Darwin
import CryptoKit
import WalletDomain
@testable import WalletAuthority
@testable import WalletNetworking
import Foundation
import Security
import Synchronization

final class HarnessClock: Sendable {
    private let file: URL
    private let anchor = ContinuousClock.now
    private struct Reading: Codable {
        let milliseconds: Double
        let uptime: UInt64
    }
    private struct State {
        var reading: Reading
        var sleepers = [UUID: (UInt64, CheckedContinuation<Void, Error>)]()
    }
    private let state: Mutex<State>
    private let waitObserver = Mutex<(@Sendable (UUID, Double, Bool) -> Void)?>(nil)

    init(root: URL) throws {
        file = root.appendingPathComponent("clock.json")
        let reading: Reading
        do { reading = try JSONDecoder().decode(Reading.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { reading = Reading(milliseconds: 0, uptime: 0) }
        state = Mutex(State(reading: reading))
    }

    func now() -> Date {
        Date(timeIntervalSince1970: state.withLock { $0.reading.milliseconds } / 1_000)
    }

    func uptime() -> UInt64 { state.withLock { $0.reading.uptime } }
    func uptimeSeconds() -> TimeInterval { Double(uptime()) / 1_000_000_000 }
    func instant() -> ContinuousClock.Instant {
        let elapsed = uptime()
        return anchor + .seconds(Int64(elapsed / 1_000_000_000)) + .nanoseconds(Int64(elapsed % 1_000_000_000))
    }
    var pendingSleeps: Int { state.withLock { $0.sleepers.count } }
    func observeWaits(_ observer: @escaping @Sendable (UUID, Double, Bool) -> Void) {
        waitObserver.withLock { $0 = observer }
    }

    func set(milliseconds: Double, uptimeMilliseconds: Double) throws {
        let nanoseconds = uptimeMilliseconds * 1_000_000
        guard milliseconds.isFinite, milliseconds >= 0, nanoseconds >= 0, nanoseconds < Double(UInt64.max) else {
            throw HarnessError.invalid("Invalid harness clock")
        }
        let reading = Reading(milliseconds: milliseconds, uptime: UInt64(nanoseconds))
        let due = try state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard reading.uptime >= state.reading.uptime else { throw HarnessError.invalid("Harness uptime moved backwards") }
            try JSONEncoder().encode(reading).write(to: file, options: .atomic)
            state.reading = reading
            let due = state.sleepers.filter { $0.value.0 <= reading.uptime }
            due.keys.forEach { state.sleepers.removeValue(forKey: $0) }
            return due.values.map(\.1)
        }
        due.forEach { $0.resume() }
    }

    func sleep(for nanoseconds: UInt64) async throws {
        let (deadline, overflow) = uptime().addingReportingOverflow(nanoseconds)
        try await sleep(until: overflow ? UInt64.max : deadline)
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let elapsed = max(.zero, anchor.duration(to: deadline)).components
        let (whole, secondsOverflow) = UInt64(elapsed.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        let fraction = UInt64((elapsed.attoseconds + 999_999_999) / 1_000_000_000)
        let (nanoseconds, fractionOverflow) = whole.addingReportingOverflow(fraction)
        try await sleep(until: secondsOverflow || fractionOverflow ? UInt64.max : nanoseconds)
    }

    func sleep(until deadline: UInt64) async throws {
        let id = UUID()
        let milliseconds = state.withLock { $0.reading.milliseconds + Double(deadline > $0.reading.uptime ? deadline - $0.reading.uptime : 0) / 1_000_000 }
        defer { waitObserver.withLock { $0 }?(id, milliseconds, false) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate = state.withLock { state -> Result<Void, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.reading.uptime >= deadline { return .success(()) }
                    state.sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
                else { waitObserver.withLock { $0 }?(id, milliseconds, true) }
            }
        } onCancel: {
            let continuation = self.state.withLock { $0.sleepers.removeValue(forKey: id)?.1 }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func sleep(until date: Date) async throws {
        let remaining = max(0, date.timeIntervalSince(now())) * 1_000_000_000
        try await sleep(for: remaining < Double(UInt64.max) ? UInt64(remaining) : UInt64.max)
    }
}

final class HarnessFixtureStorage: Sendable {
    let root: URL
    let helperURL: URL
    let clock: HarnessClock
    private let fixtureURL: URL
    private let originalURL: URL
    private let lock: AuthorityFileLock

    init(root: URL, role: String) throws {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        guard root.isFileURL, root.pathComponents.count > 2 else { throw HarnessError.invalid("Unsafe harness root") }
        let marker = root.appendingPathComponent(".approval-lifecycle-root")
        let manager = FileManager.default
        if !manager.fileExists(atPath: marker.path) {
            guard role == "bridge", try manager.contentsOfDirectory(atPath: root.path).isEmpty else {
                throw HarnessError.invalid("Harness root must be empty or contain its marker")
            }
            try Data("approval-lifecycle-v1\n".utf8).write(to: marker, options: .withoutOverwriting)
        }
        guard try Data(contentsOf: marker) == Data("approval-lifecycle-v1\n".utf8) else {
            throw HarnessError.invalid("Unexpected harness root marker")
        }
        self.root = root
        helperURL = root.appendingPathComponent("Fixture Helper.app", isDirectory: true)
        fixtureURL = root.appendingPathComponent("wallets.plist")
        originalURL = root.appendingPathComponent("original-wallets.plist")
        lock = AuthorityFileLock(fileURL: root.appendingPathComponent("fixture-wallets.lock"))
        clock = try HarnessClock(root: root)
        if role == "bridge", !manager.fileExists(atPath: fixtureURL.path) { try initialize() }
        guard manager.fileExists(atPath: fixtureURL.path) else { throw HarnessError.invalid("Missing fixture wallets") }
    }

    var keychain: Keychain {
        Keychain(copyMatching: { [self] in copyMatching($0, $1) }, add: { [self] in add($0, $1) },
            update: { [self] in update($0, $1) }, delete: { [self] in delete($0) })
    }

    func restore(walletID: String) throws {
        try withLock {
            var records = try readRecords()
            let originals = try readRecords(at: originalURL)
            guard let data = originals["org.lil.wallet.wallet." + walletID] else { throw HarnessError.invalid("Unknown fixture wallet") }
            records["org.lil.wallet.wallet." + walletID] = data
            try saveRecords(records)
        }
    }

    func originals() throws -> [WalletSnapshot] {
        try withLock {
            try readRecords(at: originalURL).compactMap { key, data in
                guard key.hasPrefix("org.lil.wallet.wallet."), let stored = WalletStoredKey.importJSON(json: data) else { return nil }
                return WalletSnapshot(WalletContainer(id: String(key.dropFirst("org.lil.wallet.wallet.".count)), key: stored))
            }.sorted { $0.id < $1.id }
        }
    }

    private func initialize() throws {
        let password = "approval-fixture-password"
        let passwordData = Data(password.utf8)
        let passwordSecret = SecretBytes(utf8: password)
        defer { passwordSecret.invalidate() }
        var records = ["org.lil.wallet.password": passwordData]
        for (name, coin, seed) in [("fixture-ethereum", WalletCoin.ethereum, UInt8(1)), ("fixture-solana", .solana, UInt8(2))] {
            guard let privateKey = WalletPrivateKey(data: Data(repeating: seed, count: 32)) else { throw HarnessError.invalid("Cannot create fixture key") }
            defer { privateKey.invalidate() }
            guard let key = WalletStoredKey.importPrivateKey(privateKey: privateKey,
                name: name, password: passwordSecret, coin: coin) else { throw HarnessError.invalid("Cannot create fixture key") }
            let wallet = WalletContainer(id: name, key: key)
            _ = try wallet.getAccount(password: passwordSecret, coin: coin)
            guard let data = key.exportJSON() else { throw HarnessError.invalid("Cannot encode fixture wallet") }
            records["org.lil.wallet.wallet." + name] = data
        }
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        guard let stored = WalletStoredKey.importHDWallet(mnemonic: mnemonic, name: "fixture-multicoin", password: passwordSecret, coin: .ethereum),
              let hd = WalletHDWallet(mnemonic: mnemonic, passphrase: ""),
              let ethereum = hd.ethereumPreviewAccounts(accountRange: 0..<2),
              let solana = hd.solanaPreviewAccounts(accountRange: 0..<2) else { throw HarnessError.invalid("Cannot create mnemonic fixture") }
        defer { hd.invalidate() }
        let wallet = WalletContainer(id: "fixture-multicoin", key: stored)
        for account in wallet.accounts { stored.removeAccountForCoinDerivationPath(coin: account.coin, derivationPath: account.derivationPath) }
        for account in ethereum + solana {
            stored.addAccountDerivation(address: account.address, coin: account.coin, derivation: account.derivation,
                derivationPath: account.derivationPath, publicKey: account.publicKey, extendedPublicKey: account.extendedPublicKey)
        }
        guard let data = stored.exportJSON() else { throw HarnessError.invalid("Cannot encode mnemonic fixture") }
        records["org.lil.wallet.wallet.fixture-multicoin"] = data
        try saveRecords(records)
        try PropertyListEncoder().encode(records).write(to: originalURL, options: .atomic)
        try clock.set(milliseconds: 1_800_000_000_000, uptimeMilliseconds: 0)
        let contents = helperURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "org.lil.wallet.approval-fixture",
            "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    }

    private func readRecords(at url: URL? = nil) throws -> [String: Data] {
        try PropertyListDecoder().decode([String: Data].self, from: Data(contentsOf: url ?? fixtureURL))
    }

    private func saveRecords(_ records: [String: Data]) throws {
        try PropertyListEncoder().encode(records).write(to: fixtureURL, options: .atomic)
    }

    private func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        try lock.acquire(timeoutNanoseconds: 2_000_000_000, pollNanoseconds: 1_000_000)
        defer { lock.release() }
        return try operation()
    }

    private func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        do {
            return try withLock {
                let query = query as NSDictionary
                let records = try readRecords()
                if query[kSecReturnAttributes as String] as? Bool == true {
                    result?.pointee = records.keys.sorted().map {
                        [kSecAttrAccount as String: $0, kSecAttrCreationDate as String: Date(timeIntervalSince1970: 1)]
                    } as CFArray
                    return errSecSuccess
                }
                guard let name = query[kSecAttrAccount as String] as? String, let data = records[name] else { return errSecItemNotFound }
                result?.pointee = data as CFData
                return errSecSuccess
            }
        } catch { return errSecIO }
    }

    private func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        mutate(attributes, attributes: attributes, mode: "add")
    }

    private func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        mutate(query, attributes: attributes, mode: "update")
    }

    private func delete(_ query: CFDictionary) -> OSStatus { mutate(query, attributes: nil, mode: "delete") }

    private func mutate(_ query: CFDictionary, attributes: CFDictionary?, mode: String) -> OSStatus {
        do {
            return try withLock {
                guard let name = (query as NSDictionary)[kSecAttrAccount as String] as? String,
                      name == "org.lil.wallet.password" || name.hasPrefix("org.lil.wallet.wallet.") else { return errSecParam }
                var records = try readRecords()
                if mode == "add", records[name] != nil { return errSecDuplicateItem }
                if mode != "add", records[name] == nil { return errSecItemNotFound }
                if mode == "delete" { records[name] = nil }
                else {
                    guard let attributes, let data = (attributes as NSDictionary)[kSecValueData as String] as? Data else { return errSecParam }
                    records[name] = data
                }
                try saveRecords(records)
                return errSecSuccess
            }
        } catch { return errSecIO }
    }
}

final class HarnessPersistence: Sendable {
    private struct NonceJournal: Decodable {
        struct Entry: Decodable, Equatable, Sendable {
            let key: EthereumNonceJournal.Key
            let requestID: Int
            let token: RequestToken
            let profileIdentifier: UUID?
            let claimID: UUID
            let lockIdentity: ExtensionRequestStoreFiles.NonceLockIdentity
            let enqueueAttempt: String
            let requestFingerprint: Data
            let admissionDeadline: Date
            let phase: String
            let transactionHash: Data?
            let protectedAtUptime: TimeInterval
        }
        let reservations: [Entry]
    }

    private struct Descriptor: Sendable { var path: String; var syncs = 0 }
    private let descriptors = Mutex([Int32: Descriptor]())
    private let acknowledgedGrantProofs = Mutex(Set<String>())
    private let nonceMaintenanceUptime = Mutex<UInt64>(0)
    private let lastJournal = Mutex<(digest: Data?, entries: [UUID: NonceJournal.Entry])>((nil, [:]))
    private let ipc: HarnessIPC

    init(ipc: HarnessIPC) { self.ipc = ipc }

    static func observeAdmissionRollback(_ payload: HarnessValue, directoryBoundary: URL) throws -> HarnessValue {
        let handle = try harnessDecodeHandle(payload["handle"])
        let attempt = try payload.requiredString("enqueueAttempt")
        let origin = try payload.requiredString("configurationKey")
        let files = ExtensionRequestStoreFiles(rootURL: directoryBoundary.appendingPathComponent("bridge", isDirectory: true),
            directoryBoundary: directoryBoundary, dependencies: .init(messages: .testingEnglish))
        return try files.withRequiredLock {
            guard let proof = try files.nonceStorage?.observeLocked() else { throw HarnessError.invalid("Missing journal storage") }
            let journal = try PropertyListDecoder().decode(NonceJournal.self, from: proof.data)
            guard proof.witnessed, let row = journal.reservations.first(where: {
                $0.requestID == handle.id && $0.token == handle.token && $0.profileIdentifier == handle.profileIdentifier && $0.enqueueAttempt == attempt
            }) else { throw HarnessError.invalid("Missing witnessed admission reservation") }
            var codec = ExtensionRequestProfileCodec()
            func profile() throws -> ExtensionRequestProfile {
                guard case .data(let data) = files.readProfileDataLocked(at: files.profileURL(handle.profileIdentifier)),
                      let profile = codec.decodeProfile(data, expectedIdentifier: handle.profileIdentifier, recoverAuthority: false)?.profile
                else { throw HarnessError.invalid("Missing durable admission profile") }
                return profile
            }
            if let saved = payload["restoreProfile"].string {
                let current = try profile()
                guard let record = current.state.records.first(where: { $0.handle == handle }), record.configurationKey == origin,
                      record.enqueueAttempt == attempt, record.requestFingerprint == row.requestFingerprint,
                      case .claimed(let claim, _) = record.state, claim.id == row.claimID, row.phase == "reserved",
                      let data = Data(base64Encoded: saved),
                      let prior = codec.decodeProfile(data, expectedIdentifier: handle.profileIdentifier, recoverAuthority: false)?.profile,
                      prior.state.authorityEpoch == current.state.authorityEpoch,
                      !prior.state.records.contains(where: { $0.handle == handle || $0.enqueueAttempt == attempt }),
                      files.publishProfileDataLocked(data, profileIdentifier: handle.profileIdentifier, failureRecovery: .readBack)
                else { throw HarnessError.invalid("Cannot restore the pre-admission profile") }
            }
            let absent = try !profile().state.records.contains { $0.handle == handle || $0.enqueueAttempt == attempt }
            let held: Bool
            let status = row.phase == "reserved" || row.phase == "broadcasting"
                ? files.nonceOwnerStatusLocked(handle: handle, identity: row.lockIdentity)
                : files.operationLockStatusLocked(handle: handle)
            switch status {
            case .held: held = true
            case .unlocked: held = false
            case .unsafe, .unavailable: throw HarnessError.invalid("Unavailable admission owner lock")
            }
            return .object(["handle": harnessHandle(handle), "enqueueAttempt": .string(attempt), "configurationKey": .string(origin),
                "payloadDigest": .string(WalletCrypto.hexString(data: row.requestFingerprint)),
                "admissionDeadline": .number((row.admissionDeadline.timeIntervalSince1970 * 1_000).rounded()),
                "claimID": .string(row.claimID.uuidString.lowercased()), "phase": .string(row.phase),
                "admissionAbsent": .bool(absent), "ownerHeld": .bool(held)])
        }
    }

    func sampleNonceUptime(_ clock: HarnessClock) -> TimeInterval {
        let uptime = clock.uptime()
        nonceMaintenanceUptime.withLock { $0 = uptime }
        return Double(uptime) / 1_000_000_000
    }

    private func verifiedNonceJournal(_ digest: Data, index: URL, directoryBoundary: URL) -> (NonceJournal, Data)? {
        let witness = index.deletingPathExtension().appendingPathExtension("used")
        guard digest.count == SHA256.Digest.byteCount,
              (try? readBounded(witness, maximum: SHA256.Digest.byteCount, directoryBoundary: directoryBoundary)) == digest,
              let data = try? readBounded(index, maximum: 2 * 1024 * 1024, directoryBoundary: directoryBoundary),
              Data(SHA256.hash(data: data)) == digest,
              let journal = try? PropertyListDecoder().decode(NonceJournal.self, from: data) else { return nil }
        return (journal, data)
    }

    @concurrent
    func signingNonceEvidence(_ context: AuthorityExecutionContext, directoryBoundary: URL) async throws -> [String: HarnessValue] {
        guard let transaction = context.transaction, let network = context.network else { return [:] }
        guard let nonce = transaction.nonce.flatMap({ EthereumQuantity.parseUInt256($0, allowPrefixless: true) }),
              let address = WalletEncoding.hexData(transaction.from) else { return ["nonceReservations": .null] }
        let key = EthereumNonceJournal.Key(chainID: network.network.chainId, address: address, nonce: nonce.toData(minLength: 32))
        let root = directoryBoundary.appendingPathComponent("bridge", isDirectory: true)
        let dependencies = ExtensionRequestFileStore.Dependencies(messages: .testingEnglish)
        let files = ExtensionRequestStoreFiles(rootURL: root, directoryBoundary: directoryBoundary, dependencies: dependencies)
        let slot: [String: HarnessValue] = ["chainId": .string(String(key.chainID)), "address": .string("0x" + WalletEncoding.hexString(key.address)),
                                            "nonce": .string("0x" + WalletEncoding.hexString(key.nonce))]
        let unavailable: [String: HarnessValue] = ["ethereumTransaction": .object(slot), "nonceReservations": .null]
        enum Read { case busy, evidence([String: HarnessValue]) }
        func readEvidence() -> Read {
            guard let proof = try? files.nonceStorage?.observeLocked(),
                  let journal = try? PropertyListDecoder().decode(NonceJournal.self, from: proof.data),
                  let heldLocks = try? files.observedHeldOperationLockNamesLocked()
            else { return .evidence(unavailable) }
            var rows = [HarnessValue]()
            for row in journal.reservations where row.key == key {
                let owner = RequestHandle(id: row.requestID, token: row.token, profileIdentifier: row.profileIdentifier)
                if owner == context.handle, row.phase == "reserved", !proof.witnessed {
                    guard let sealed = lastJournal.withLock({ $0.entries[row.claimID] }), sealed.phase == "reserved",
                          sealed.requestID == row.requestID, sealed.profileIdentifier == row.profileIdentifier,
                          sealed.token == row.token, sealed.key == row.key, sealed.lockIdentity == row.lockIdentity else { return .evidence(unavailable) }
                }
                let name = files.operationLockURL(owner).lastPathComponent
                let held: Bool
                if row.phase == "reserved" || row.phase == "broadcasting" {
                    switch files.nonceOwnerStatusLocked(handle: owner, identity: row.lockIdentity) {
                    case .held: held = true
                    case .unlocked: held = false
                    case .unsafe, .unavailable: return .evidence(unavailable)
                    }
                } else {
                    held = heldLocks.contains(name)
                }
                rows.append(HarnessValue.object(slot).merging(["handle": harnessHandle(owner), "claimID": .string(row.claimID.uuidString.lowercased()),
                    "phase": .string(row.phase), "ownerHeld": .bool(held), "protectedAtMilliseconds": .number(row.protectedAtUptime * 1_000)]))
            }
            return .evidence(["ethereumTransaction": .object(slot), "nonceReservations": .array(rows),
                              "heldOperationLocks": .array(heldLocks.sorted().map(HarnessValue.string))])
        }
        var reportDelayAt: ContinuousClock.Instant? = ContinuousClock.now + .nanoseconds(Int64(dependencies.crossProcessLockTimeoutNanoseconds))
        while true {
            try Task.checkCancellation()
            let read = files.withExistingStoreLock(unavailable: Read.evidence(unavailable), missing: .evidence(unavailable),
                busy: .busy, withoutProfileDirectory: { _ in readEvidence() }, readEvidence)
            if case .evidence(let evidence) = read { return evidence }
            if let deadline = reportDelayAt, ContinuousClock.now >= deadline {
                ipc.event("observation", details: .object([
                    "boundary": .string("ethereum.nonceEvidenceDelayed"), "handle": harnessHandle(context.handle),
                    "executionID": context.executionID.map { .string($0.uuidString.lowercased()) } ?? .null
                ]))
                reportDelayAt = nil
            }
            try await Task.sleep(nanoseconds: dependencies.crossProcessLockPollNanoseconds)
        }
    }

    func fileIO(directoryBoundary: URL) -> ExtensionRequestStoreFiles.IO {
        var io = ExtensionRequestStoreFiles.IO(
            persistence: DurableProfilePersistence(
                directoryBoundary: directoryBoundary, operations: operations(directoryBoundary: directoryBoundary)
            ))
        let baseIO = io
        let nonceIndex = directoryBoundary.appendingPathComponent("bridge/ethereum-nonce-reservations.state").standardizedFileURL
        let nonceMarker = nonceIndex.deletingPathExtension().appendingPathExtension("sha256")
        let pendingObservation = Mutex<(data: Data, writeUptime: UInt64?)?>(nil)
        @Sendable func observeVerifiedCheckpoints(_ digest: Data) {
            guard self.lastJournal.withLock({ $0.digest != digest }),
                  let (journal, data) = self.verifiedNonceJournal(digest, index: nonceIndex, directoryBoundary: directoryBoundary) else { return }
            let changed = self.lastJournal.withLock { previous in
                var entries = [UUID: NonceJournal.Entry]()
                var changed = [(row: NonceJournal.Entry, previousPhase: String?)]()
                for row in journal.reservations {
                    let prior = previous.entries[row.claimID]
                    if row.transactionHash != nil, prior != row { changed.append((row, prior?.phase)) }
                    entries[row.claimID] = row
                }
                previous = (digest, entries)
                return changed
            }
            let writeUptime = pendingObservation.withLock { $0?.data == data ? $0?.writeUptime : nil }
            for (row, previousPhase) in changed {
                guard let hash = row.transactionHash else { continue }
                let handle = RequestHandle(id: row.requestID, token: row.token, profileIdentifier: row.profileIdentifier)
                var details: [String: HarnessValue] = ["boundary": .string("ethereum.nonceCheckpoint"),
                    "handle": harnessHandle(handle), "claimID": .string(row.claimID.uuidString.lowercased()),
                    "transactionID": .string("0x" + WalletEncoding.hexString(hash)), "phase": .string(row.phase),
                    "chainId": .string(String(row.key.chainID)), "address": .string("0x" + WalletEncoding.hexString(row.key.address)),
                    "nonce": .string("0x" + WalletEncoding.hexString(row.key.nonce)),
                    "protectedAtMilliseconds": .number(row.protectedAtUptime * 1_000)]
                if let writeUptime, previousPhase == "broadcasting", row.phase == "retained" || row.phase == "accepted" {
                    details["maintenanceUptimeMilliseconds"] = .number(Double(writeUptime) / 1_000_000_000 * 1_000)
                }
                self.ipc.event("observation", details: .object(details))
            }
        }
        @Sendable func confirmNoncePublication(_ digest: Data) {
            guard digest.count == SHA256.Digest.byteCount else { return }
            observeVerifiedCheckpoints(digest)
            let data: Data? = pendingObservation.withLock { pending in
                guard let data = pending?.data, Data(SHA256.hash(data: data)) == digest else { return nil }
                pending = nil
                return data
            }
            if let data { self.observeNonceMaintenance(data) }
        }
        io.replace = { [self] data, url in
            if url.standardizedFileURL == directoryBoundary.appendingPathComponent("bridge/wallet-authority-revocations.state").standardizedFileURL {
                try confirmPublishedGrants(directoryBoundary: directoryBoundary)
            }
            try prepareGrantCandidate(data: data, url: url, directoryBoundary: directoryBoundary)
            let profile = isProfile(url, directoryBoundary: directoryBoundary) ? url.lastPathComponent : nil
            if url.standardizedFileURL == nonceIndex {
                let uptime = nonceMaintenanceUptime.withLock { $0 }
                pendingObservation.withLock { $0 = (data, uptime) }
            }
            let publications = profile == nil ? [] : popupNoncePublications(data: data, url: url, directoryBoundary: directoryBoundary)
            try HarnessOperation.$popupNoncePublications.withValue(publications) {
                try HarnessOperation.$requestProfileFile.withValue(profile) { try baseIO.replace(data, url) }
            }
            if url.standardizedFileURL == nonceMarker { confirmNoncePublication(data) }
            try confirmPublishedGrant(at: url, directoryBoundary: directoryBoundary)
        }
        io.synchronizePublishedFile = { [self] url in
            try baseIO.synchronizePublishedFile(url)
            if url.standardizedFileURL == nonceIndex,
               let data = try? readBounded(url, maximum: 2 * 1024 * 1024, directoryBoundary: directoryBoundary) {
                pendingObservation.withLock {
                    if $0?.data != data { $0 = (data, nil) }
                }
            }
            if url.standardizedFileURL == nonceIndex || url.standardizedFileURL == nonceMarker,
               let digest = try? readBounded(nonceMarker, maximum: SHA256.Digest.byteCount, directoryBoundary: directoryBoundary) {
                confirmNoncePublication(digest)
            }
            try confirmPublishedGrant(at: url, directoryBoundary: directoryBoundary)
        }
        io.readSnapshot = { [self] url, maximumBytes in
            let result = baseIO.readSnapshot(url, maximumBytes)
            if case .data(let data) = result {
                if url.standardizedFileURL == nonceMarker { observeVerifiedCheckpoints(data) }
                do { try confirmPublishedGrant(data: data, url: url, directoryBoundary: directoryBoundary) }
                catch { return .unavailable }
            }
            return result
        }
        return io
    }

    private func observeNonceMaintenance(_ data: Data) {
        guard let index = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              index["reservations"] is [[String: Any]] else { return }
        ipc.event("observation", details: .object(["boundary": .string("ethereum.nonceIndexPublished"),
            "uptimeMilliseconds": .number(nonceMaintenanceUptime.withLock { Double($0) / 1_000_000 })]))
    }

    private func operations(directoryBoundary: URL) -> DurableProfilePersistence.Operations {
        let live = DurableProfilePersistence.Operations.live
        var operations = live
        operations.files.directories.openDirectory = { [self] path in
            let descriptor = try live.files.directories.openDirectory(path)
            descriptors.withLock { $0[descriptor] = Descriptor(path: path) }
            return descriptor
        }
        operations.files.directories.openDirectoryAt = { [self] directory, name in
            let descriptor = try live.files.directories.openDirectoryAt(directory, name)
            descriptors.withLock { state in
                state[descriptor] = Descriptor(path: (state[directory]?.path ?? "") + "/" + name)
            }
            return descriptor
        }
        operations.files.openFile = { [self] directory, name, flags, mode in
            let descriptor = try live.files.openFile(directory, name, flags, mode)
            descriptors.withLock { state in
                state[descriptor] = Descriptor(path: (state[directory]?.path ?? "") + "/" + name)
            }
            return descriptor
        }
        operations.files.metadata = { [self] descriptor in
            let details = details(descriptor)
            try ipc.checkpointSync("persistence.stat.before", details: details)
            let metadata = try live.files.metadata(descriptor)
            try ipc.checkpointSync("persistence.stat.after", details: details)
            return metadata
        }
        operations.files.read = { [self] descriptor, bytes, count in
            let details = details(descriptor).merging(["requestedBytes": .number(Double(count))])
            try ipc.checkpointSync("persistence.read.before", details: details)
            let read = try live.files.read(descriptor, bytes, count)
            try ipc.checkpointSync("persistence.read.after", details: details.merging(["readBytes": .number(Double(read))]))
            return read
        }
        operations.write = { [self] descriptor, bytes, count in
            let details = details(descriptor).merging(["requestedBytes": .number(Double(count))])
            try ipc.checkpointSync("persistence.write.before", details: details)
            let written = try live.write(descriptor, bytes, min(count, ipc.partialWriteBytes ?? count))
            try ipc.checkpointSync(
                "persistence.write.after", details: details.merging(["writtenBytes": .number(Double(written))]))
            return written
        }
        operations.fullSync = { [self] descriptor in
            let count = descriptors.withLock { state in
                state[descriptor]?.syncs += 1
                return state[descriptor]?.syncs ?? 1
            }
            let stage = count == 1 ? "fileSync" : "finalSync"
            try ipc.checkpointSync("persistence.\(stage).before", details: details(descriptor))
            try live.fullSync(descriptor)
            if stage == "finalSync", let path = descriptors.withLock({ $0[descriptor]?.path }) {
                try confirmPublishedGrant(at: URL(fileURLWithPath: path), directoryBoundary: directoryBoundary)
            }
            try ipc.checkpointSync("persistence.\(stage).after", details: details(descriptor))
        }
        operations.rename = { [self] directory, source, destination in
            let details = details(directory).merging(["source": .string(source), "destination": .string(destination)])
            try ipc.checkpointSync("persistence.rename.before", details: details)
            try live.rename(directory, source, destination)
            if destination == HarnessOperation.requestProfileFile {
                // Acknowledge these transitions before another worker can publish the next profile.
                for publication in HarnessOperation.popupNoncePublications {
                    try ipc.publishSync("observation", details: publication)
                }
            }
            if let parent = descriptors.withLock({ $0[directory]?.path }) {
                let sourcePath = (parent as NSString).appendingPathComponent(source)
                let destinationPath = (parent as NSString).appendingPathComponent(destination)
                descriptors.withLock { state in
                    for descriptor in state.keys where state[descriptor]?.path == sourcePath {
                        state[descriptor]?.path = destinationPath
                    }
                }
                try confirmPublishedGrant(at: URL(fileURLWithPath: destinationPath), directoryBoundary: directoryBoundary)
            }
            try ipc.checkpointSync("persistence.rename.after", details: details)
        }
        operations.syncDirectory = { [self] directory in
            try ipc.checkpointSync("persistence.directorySync.before", details: details(directory))
            try live.syncDirectory(directory)
            try ipc.checkpointSync("persistence.directorySync.after", details: details(directory))
        }
        operations.files.close = { [self] descriptor in
            descriptors.withLock { _ = $0.removeValue(forKey: descriptor) }
            live.files.close(descriptor)
        }
        operations.files.directories.close = operations.files.close
        return operations
    }

    private func details(_ descriptor: Int32) -> HarnessValue {
        .object(["path": .string(descriptors.withLock { $0[descriptor]?.path ?? "unknown" })])
    }

    private func isProfile(_ url: URL, directoryBoundary: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL == directoryBoundary
            .appendingPathComponent("bridge/profiles-v\(ExtensionRequestProfile.profileSchemaVersion)", isDirectory: true).standardizedFileURL &&
            url.pathExtension == "state"
    }

    private func popupNoncePublications(data: Data, url: URL, directoryBoundary: URL) -> [HarnessValue] {
        let decoder = PropertyListDecoder()
        guard let after = try? decoder.decode(ExtensionRequestProfile.State.self, from: data) else { return [] }
        let transfers = after.records.filter { $0.state.request?.provider == .ethereum && $0.state.request?.name == "signTransaction" }
        guard !transfers.isEmpty,
              let beforeData = try? readBounded(url, maximum: ExtensionRequestProfile.maximumProfileBytes, directoryBoundary: directoryBoundary),
              let before = try? decoder.decode(ExtensionRequestProfile.State.self, from: beforeData) else { return [] }
        let identity = HarnessOperation.identity
        let commandHandle = try? harnessDecodeHandle(identity)
        let commandClaim = identity["claimID"].string.flatMap(UUID.init(uuidString:))
        return transfers.compactMap { current in
            guard let previous = before.records.first(where: { $0.handle == current.handle }) else { return nil }
            let operation = ipc.role == "bridge" && current.handle == commandHandle ? HarnessOperation.name : nil
            let boundary: String
            let claimID: UUID
            var nonceDisposition: String?
            switch (previous.state, current.state) {
            case (.pending, .claimed(let claim, .ordinary)) where operation == "claim" && identity["popupTransactionReview"].bool == true:
                boundary = "ethereum.popupNonceClaim"
                claimID = claim.id
            case (.claimed(let claim, .ordinary), .claimed(let updated, .ordinary))
                where operation == "authorize" && claim.id == updated.id && previous.replacementNonce != current.replacementNonce:
                boundary = "ethereum.popupNonceConfirmed"
                claimID = claim.id
            case (.claimed(let claim, .ordinary), .pending):
                boundary = "ethereum.popupClaimReleased"
                claimID = claim.id
                if commandClaim == claim.id, operation == "returnToReview" { nonceDisposition = "confirmed" }
                else if commandClaim == claim.id, operation == "abandon", identity["discardPopupNonce"].bool == true { nonceDisposition = "restored" }
                else { nonceDisposition = "preserved" }
            default: return nil
            }
            return .object(["boundary": .string(boundary), "handle": harnessHandle(current.handle), "claimID": .string(claimID.uuidString.lowercased()),
                "nonceDisposition": nonceDisposition.map(HarnessValue.string) ?? .null,
                "approvalLabel": HarnessOperation.popupApprovalLabel.map(HarnessValue.string) ?? .null,
                "manualNonce": current.replacementNonce.map { .string($0.nonce) } ?? .null,
                "draftClaimID": current.replacementNonce?.popupDraft.map { .string($0.claimID.uuidString.lowercased()) } ?? .null])
        }
    }

    private func prepareGrantCandidate(data: Data, url: URL, directoryBoundary: URL) throws {
        guard isProfile(url, directoryBoundary: directoryBoundary), HarnessOperation.name == "completion",
              let handle = try? harnessDecodeHandle(HarnessOperation.identity),
              let executionID = HarnessOperation.identity["executionID"].string,
              UUID(uuidString: executionID) != nil else { return }
        let beforeData = try readBounded(url, maximum: 16 * 1024 * 1024, directoryBoundary: directoryBoundary)
        let before = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: beforeData)
        let after = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: data)
        guard before.profileIdentifier == handle.profileIdentifier, after.profileIdentifier == handle.profileIdentifier,
              let oldRecord = before.records.first(where: { $0.handle == handle }),
              case .claimed(let claim, _) = oldRecord.state,
              let record = after.records.first(where: { $0.handle == handle }),
              record.configurationKey == oldRecord.configurationKey, record.requestFingerprint == oldRecord.requestFingerprint,
              case .completed(let completion) = record.state,
              let response = ExtensionRequestProfileCodec.decodeResponseData(completion.response, id: handle.id),
              response.approvalCommitted, case .result = response.payload,
              ["requestAccounts", "connect", "switchAccount"].contains(claim.payload.name), response.name == claim.payload.name,
              response.provider == (claim.payload.provider == .unknown && claim.payload.name == "switchAccount" ? .multiple : claim.payload.provider) else { return }
        let digest = Self.profileDigest(data)
        let proof = HarnessValue.object([
            "handle": harnessHandle(handle), "executionID": .string(executionID),
            "configurationKey": .string(record.configurationKey),
            "state": try HarnessValue.convert(ExtensionRequestProfile.authoritySnapshot(after, configurationKey: record.configurationKey).json),
            "response": try HarnessValue.convert(response.json(messages: .testingEnglish)), "profileSHA256": .string(digest),
            "creatorEpoch": .string(ipc.epoch), "creatorRole": .string(ipc.role),
        ])
        let candidate = candidateURL(digest, directoryBoundary: directoryBoundary)
        try FileManager.default.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: candidate.path) {
            let existing = try readCandidate(candidate, digest: digest, directoryBoundary: directoryBoundary)
            guard try harnessDecodeHandle(existing["handle"]) == handle,
                  existing["configurationKey"].string == record.configurationKey else {
                throw HarnessError.invalid("Grant candidate identity changed")
            }
            if existing["executionID"].string == executionID { return }
            let published = try readBounded(url, maximum: 16 * 1024 * 1024, directoryBoundary: directoryBoundary)
            guard published == beforeData, Self.profileDigest(published) != digest else {
                throw HarnessError.invalid("Cannot replace a published grant candidate")
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(proof)
        guard encoded.count <= 1_048_576 else { throw HarnessError.invalid("Grant candidate exceeds its bound") }
        try DurableProfilePersistence(directoryBoundary: directoryBoundary).replace(encoded, at: candidate)
    }

    private func confirmPublishedGrants(directoryBoundary: URL) throws {
        guard HarnessOperation.taskID != nil else { return }
        let directory = directoryBoundary.appendingPathComponent("bridge/profiles-v\(ExtensionRequestProfile.profileSchemaVersion)", isDirectory: true)
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw HarnessError.invalid("Invalid grant profile directory")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard names.count <= 20_000 else { throw HarnessError.invalid("Grant profile inventory exceeds its bound") }
        for name in names.sorted() where name.hasSuffix(".state") {
            let profile = String(name.dropLast(".state".count))
            guard profile == "default" || UUID(uuidString: profile)?.uuidString.lowercased() == profile else {
                throw HarnessError.invalid("Invalid grant profile identity")
            }
            try confirmPublishedGrant(at: directory.appendingPathComponent(name), directoryBoundary: directoryBoundary)
        }
    }

    private func confirmPublishedGrant(at url: URL, directoryBoundary: URL) throws {
        guard isProfile(url, directoryBoundary: directoryBoundary), HarnessOperation.taskID != nil else { return }
        try confirmPublishedGrant(data: readBounded(url, maximum: 16 * 1024 * 1024, directoryBoundary: directoryBoundary), url: url, directoryBoundary: directoryBoundary)
    }

    private func confirmPublishedGrant(data: Data, url: URL, directoryBoundary: URL) throws {
        guard isProfile(url, directoryBoundary: directoryBoundary), HarnessOperation.taskID != nil else { return }
        let digest = Self.profileDigest(data)
        guard !acknowledgedGrantProofs.withLock({ $0.contains(digest) }) else { return }
        let candidate = candidateURL(digest, directoryBoundary: directoryBoundary)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return }
        let proof = try readCandidate(candidate, digest: digest, directoryBoundary: directoryBoundary)
        let handle = try harnessDecodeHandle(proof["handle"])
        let profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: data)
        guard profile.profileIdentifier == handle.profileIdentifier,
              url.lastPathComponent == "\(handle.profileIdentifier?.uuidString.lowercased() ?? "default").state",
              let record = profile.records.first(where: { $0.handle == handle }),
              record.configurationKey == proof["configurationKey"].string,
              case .completed(let completion) = record.state,
              let response = ExtensionRequestProfileCodec.decodeResponseData(completion.response, id: handle.id),
              response.approvalCommitted, case .result = response.payload else {
            throw HarnessError.invalid("Published grant does not match its candidate")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(proof["state"]) == encoder.encode(HarnessValue.convert(
            ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: record.configurationKey).json)),
              try encoder.encode(proof["response"]) == encoder.encode(HarnessValue.convert(response.json(messages: .testingEnglish))) else {
            throw HarnessError.invalid("Published grant snapshot changed")
        }
        try ipc.publishSync("grantProof", details: proof)
        acknowledgedGrantProofs.withLock { _ = $0.insert(digest) }
    }

    private func candidateURL(_ digest: String, directoryBoundary: URL) -> URL {
        directoryBoundary.appendingPathComponent("grant-proofs", isDirectory: true).appendingPathComponent(digest + ".json")
    }

    private func readCandidate(_ url: URL, digest: String, directoryBoundary: URL) throws -> HarnessValue {
        let value = try JSONDecoder().decode(HarnessValue.self, from: readBounded(url, maximum: 1_048_576, directoryBoundary: directoryBoundary))
        guard value["profileSHA256"].string == digest, let executionID = value["executionID"].string,
              UUID(uuidString: executionID) != nil, let creatorEpoch = value["creatorEpoch"].string, !creatorEpoch.isEmpty,
              ["bridge", "approval"].contains(value["creatorRole"].string ?? "") else {
            throw HarnessError.invalid("Invalid grant candidate")
        }
        return value
    }

    private func readBounded(_ url: URL, maximum: Int, directoryBoundary: URL) throws -> Data {
        let persistence = DurableProfilePersistence(directoryBoundary: directoryBoundary)
        guard case .data(let data) = persistence.readSnapshot(at: url, maximumBytes: maximum) else {
            throw HarnessError.invalid("Invalid grant evidence file")
        }
        return data
    }

    private static func profileDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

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

    enum ProfileCachePolicy {
        case update, readOnly
    }

    enum ProfileSnapshot {
        case decoded(ExtensionRequestProfileCodec.DecodedProfile)
        case missing, corrupt, unavailable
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

    private static let profileDirectoryName = "profiles-v10"
    private static let operationLockDirectoryName = "operation-locks-v10"
    private static let nonceOwnerPrefix = "ethereum-owner-"

    private let rootURL: URL?
    private let directoryBoundary: URL?
    private let storeLock: CrossProcessFileLock?
    private let lockTimeout: UInt64
    private let lockPoll: UInt64
    private let io: IO
    private let profileCodec = Mutex(ExtensionRequestProfileCodec())
    let nonceStorage: EthereumNonceJournal.Storage?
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
        let io = dependencies.fileIO ?? IO.live(directoryBoundary: directoryBoundary)
        self.io = io
        nonceStorage = rootURL.map { EthereumNonceJournal.Storage(rootURL: $0, io: io) }
        storeLock = dependencies.crossProcessLock ?? rootURL.map {
            CrossProcessFileLock(fileURL: $0.appendingPathComponent("bridge-v9.lock"), directoryBoundary: directoryBoundary)
        }
    }

    func discoverProfileIdentitiesLocked() -> [ProfileFileIdentity] {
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
            ).compactMap(profileFileIdentity(for:))
        } catch {
            return []
        }
    }

    func acquireOperationLeaseLocked(for handle: RequestHandle) -> ExtensionBridge.OperationLease? {
        guard prepareDirectoriesLocked() else { return nil }
        let url = operationLockURL(handle)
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

    func readProfileLocked(
        profileIdentifier: UUID?, recoverAuthority: Bool, cache: ProfileCachePolicy
    ) -> ProfileSnapshot {
        let snapshot = readProfileDataLocked(at: profileURL(profileIdentifier))
        func decode(_ codec: inout ExtensionRequestProfileCodec) -> ProfileSnapshot {
            switch snapshot {
            case .data(let data):
                guard let decoded = codec.decodeProfile(data, expectedIdentifier: profileIdentifier, recoverAuthority: recoverAuthority)
                else { return .corrupt }
                return .decoded(decoded)
            case .missing:
                codec.invalidate()
                return .missing
            case .corrupt:
                codec.invalidate()
                return .corrupt
            case .unavailable:
                codec.invalidate()
                return .unavailable
            }
        }
        switch cache {
        case .readOnly:
            var copy = profileCodec.withLock { $0 }
            return decode(&copy)
        case .update:
            return profileCodec.withLock { codec in
                let result = decode(&codec)
                codec.scheduleEvictionIfNeeded {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak self] in
                        self?.profileCodec.withLock { $0.evict() }
                    }
                }
                return result
            }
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

    func nonceOwnerURL(_ handle: RequestHandle) -> URL {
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

    func retainNonceOwnerLocked(_ identity: NonceLockIdentity, handle: RequestHandle) throws {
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

    static func isOperationLockName(_ name: String) -> Bool {
        guard name.hasSuffix(".lock") else { return false }
        let stem = name.dropLast(5)
        guard stem.count > 37, stem.dropLast(36).last == "-",
              RequestToken(rawValue: String(stem.suffix(36))) != nil else { return false }
        let profile = String(stem.dropLast(37))
        return profile == "default" || UUID(uuidString: profile)?.uuidString.lowercased() == profile
    }

    func nonceOwnerLinksLocked() throws -> [URL] {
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

    func synchronizeFileLocked(at url: URL) -> Bool {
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
            if withoutProfileDirectory != nil, let nonceStorage {
                guard nonceStorage.urls.allSatisfy({ regularFileStatusLocked(at: $0) == .missing }) else { return unavailable }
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
        defer { profileCodec.withLock { $0.invalidate() } }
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

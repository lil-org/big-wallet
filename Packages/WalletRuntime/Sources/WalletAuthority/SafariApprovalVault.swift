import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import CryptoKit
import CommonCrypto
import Darwin
import Foundation
import Synchronization
import LocalAuthentication
import OSLog
import Security

final class SafariApprovalReconciliationActivity: Sendable {
    private struct Resources: Sendable {
        let lease: SafariApprovalVault.CoordinationLease?
        let end: (@Sendable () -> Void)?

        func finish() {
            lease?.release()
            end?()
        }
    }

    private struct State {
        var active = true
        var operations = 0
        var lease: SafariApprovalVault.CoordinationLease?
        var end: (@Sendable () -> Void)?

        mutating func retireIfIdle() -> Resources? {
            guard !active, operations == 0 else { return nil }
            let resources = Resources(lease: lease, end: end)
            lease = nil
            end = nil
            return resources
        }
    }

    private let state = Mutex(State())

    init?(begin: (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?) {
        guard let end = begin({ [weak self] in self?.finish() }) else {
            finish()
            return nil
        }
        let installed = state.withLock { state in
            guard state.active else { return false }
            state.end = end
            return true
        }
        guard installed else {
            end()
            return nil
        }
    }

    func withActive<Result>(_ operation: () throws -> Result) throws -> Result {
        let admitted = state.withLock { state in
            guard state.active else { return false }
            state.operations += 1
            return true
        }
        guard admitted else { throw CancellationError() }
        defer {
            let resources = state.withLock { state in
                state.operations -= 1
                return state.retireIfIdle()
            }
            resources?.finish()
        }
        return try operation()
    }

    func checkCancellation() throws {
        guard state.withLock({ $0.active }) else { throw CancellationError() }
    }

    func acquireLease(from vault: SafariApprovalVault) throws -> SafariApprovalVault.CoordinationLease? {
        try withActive {
            let acquired = try vault.tryAcquireCoordinationLease()
            state.withLock { $0.lease = acquired }
            return acquired
        }
    }

    func finish() {
        let resources = state.withLock { state in
            state.active = false
            return state.retireIfIdle()
        }
        resources?.finish()
    }

    deinit { finish() }
}

struct SafariApprovalWalletRecord: Codable, Equatable, Sendable {
    let walletID: String
    var storedKeyJSON: Data
}

struct SafariApprovalSourceSnapshot: Sendable {
    let catalog: WalletAccountCatalog
    var password: SecretBytes
    var wallets: [SafariApprovalWalletRecord]
    var unavailableWalletIDs = Set<String>()
#if os(iOS) || os(visionOS)
    var observation: WalletRepository.VaultObservation?
#endif

    mutating func resetSecrets() {
        password.invalidate()
        for index in wallets.indices {
            wallets[index].storedKeyJSON.resetBytes(
                in: 0..<wallets[index].storedKeyJSON.count
            )
        }
        wallets.removeAll(keepingCapacity: false)
    }
}

enum SafariApprovalKeyAvailability: Equatable, Sendable {
    case present
    case authenticationRequired
    case missing
    case unavailable(OSStatus)

    var permitsPublishedEnvelope: Bool {
        switch self {
        case .present, .authenticationRequired:
            return true
        case .missing, .unavailable:
            return false
        }
    }
}

private enum SafariApprovalDiagnostics {
    private static let logger = Logger(
        subsystem: "org.lil.wallet",
        category: "SafariApprovalVault"
    )

    static func record(_ operation: String, error: Swift.Error) {
        if let failure = error as? SafariApprovalVault.Error,
           case .keychainFailure(let status) = failure {
            logger.error("\(operation, privacy: .public) failed: OSStatus=\(status)")
        } else {
            let error = error as NSError
            logger.error("\(operation, privacy: .public) failed: domain=\(error.domain, privacy: .public) code=\(error.code)")
        }
    }
}

struct SafariApprovalKeyIdentity: Hashable, Sendable {
    let generation: UUID
    let account: WalletAccountDescriptor

    func keychainAccount() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(account))
        let accountDigest = digest.map { String(format: "%02x", $0) }.joined()
        return generation.uuidString.lowercased() + ":" + accountDigest
    }
}

final class SafariApprovalAuthenticationContext: Sendable {
    // LAContext.invalidate cancels pending authentication; it must bypass a blocked protected-key read.
    nonisolated(unsafe) private let context: LAContext
    private let access = Mutex(())
    private let invalidated = Mutex(false)
    let identity: ObjectIdentifier

    init() {
        let context = LAContext()
        self.context = context
        identity = ObjectIdentifier(context)
    }

    var isInvalidated: Bool { invalidated.withLock { $0 } }

    func read<Value: Sendable>(_ operation: @Sendable (LAContext) throws -> Value) rethrows -> Value {
        try access.withLock { _ in try operation(context) }
    }

    func invalidate() {
        let shouldInvalidate = invalidated.withLock { invalidated in
            guard !invalidated else { return false }
            invalidated = true
            return true
        }
        if shouldInvalidate { context.invalidate() }
    }

    func evaluate(policy: LAPolicy, reason: String) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                read { context in
                    context.evaluatePolicy(policy, localizedReason: reason) { succeeded, _ in
                        continuation.resume(returning: succeeded)
                    }
                }
            }
        } onCancel: {
            self.invalidate()
        }
    }
}

protocol SafariApprovalKeyStoring: AnyObject, Sendable {
    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws
    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes
    func availability(
        identities: [SafariApprovalKeyIdentity]
    ) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability]
    func removeAll() throws
}

protocol SafariApprovalIntegrityKeyStoring: AnyObject, Sendable {
    func loadOrCreate() throws -> SecretBytes
}

final class SafariApprovalIntegrityKeychainStore:
    SafariApprovalIntegrityKeyStoring {

    private enum LoadResult {
        case success(SecretBytes)
        case failure(OSStatus)
    }

    static let accessGroup = "8DXC3N7E7P.org.lil.keychain"
    static let service = "org.lil.wallet.safari-approval-integrity.v1"
    static let account = "source-snapshot-hmac"
    static var accessibility: CFString { kSecAttrAccessibleWhenUnlockedThisDeviceOnly }

    typealias Add = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias CopyMatching = @Sendable (
        CFDictionary,
        UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus
    typealias RandomKey = @Sendable () throws -> SecretBytes

    private let add: Add
    private let copyMatching: CopyMatching
    private let randomKey: RandomKey

    init(
        add: @escaping Add = { SecItemAdd($0, $1) },
        copyMatching: @escaping CopyMatching = { SecItemCopyMatching($0, $1) },
        randomKey: @escaping RandomKey = { try SafariApprovalVault.makeRandomKey() }
    ) {
        self.add = add
        self.copyMatching = copyMatching
        self.randomKey = randomKey
    }

    func loadOrCreate() throws -> SecretBytes {
        switch load() {
        case .success(let key):
            guard key.count == 32 else {
                throw SafariApprovalVault.Error.invalidKey
            }
            return key
        case .failure(let status) where status == errSecItemNotFound:
            break
        case .failure(let status):
            throw SafariApprovalVault.Error.keychainFailure(status)
        }

        let key = try randomKey()
        guard key.count == 32 else {
            key.invalidate()
            throw SafariApprovalVault.Error.invalidKey
        }
        let status = try key.withTemporaryData { add(Self.storeQuery($0) as CFDictionary, nil) }
        if status == errSecSuccess {
            return key
        }
        key.invalidate()
        if status == errSecDuplicateItem,
           case .success(let existing) = load(),
           existing.count == 32 {
            return existing
        }
        throw SafariApprovalVault.Error.keychainFailure(status)
    }

    static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static var loadQuery: [String: Any] {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    static func storeQuery(_ key: Data) -> [String: Any] {
        var query = baseQuery
        query[kSecValueData as String] = key
        query[kSecAttrAccessible as String] = accessibility
        return query
    }

    private func load() -> LoadResult {
        var item: CFTypeRef?
        let status = copyMatching(Self.loadQuery as CFDictionary, &item)
        guard status == errSecSuccess else { return .failure(status) }
        guard var key = item as? Data else { return .failure(errSecDecode) }
        defer { key.resetBytes(in: 0..<key.count) }
        return .success(SecretBytes(copying: key))
    }
}

final class SafariApprovalKeychainStore: SafariApprovalKeyStoring {

    static let accessGroup = "8DXC3N7E7P.org.lil.wallet.safari-approval"
    static let service = "org.lil.wallet.safari-approval-key.v1"
    static var accessibility: CFString { kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly }
    static let accessControlFlags = SecAccessControlCreateFlags.userPresence

    typealias Add = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias CopyMatching = @Sendable (
        CFDictionary,
        UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus
    typealias Delete = @Sendable (CFDictionary) -> OSStatus

    private let add: Add
    private let copyMatching: CopyMatching
    private let delete: Delete

    init(
        add: @escaping Add = { SecItemAdd($0, $1) },
        copyMatching: @escaping CopyMatching = { SecItemCopyMatching($0, $1) },
        delete: @escaping Delete = { SecItemDelete($0) }
    ) {
        self.add = add
        self.copyMatching = copyMatching
        self.delete = delete
    }

    func store(_ key: SecretBytes, identity: SafariApprovalKeyIdentity) throws {
        guard key.count == 32 else { throw SafariApprovalVault.Error.invalidKey }
        var accessControlError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            Self.accessibility,
            Self.accessControlFlags,
            &accessControlError
        ) else {
            throw SafariApprovalVault.Error.keychainFailure(errSecParam)
        }

        let status = try key.withTemporaryData { data in
            var addQuery = try Self.baseQuery(identity: identity)
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessControl as String] = accessControl
            return add(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw SafariApprovalVault.Error.keychainFailure(status)
        }
    }

    func load(identity: SafariApprovalKeyIdentity, context: LAContext) throws -> SecretBytes {
        let query = try Self.loadQuery(identity: identity, context: context)
        var item: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, var key = item as? Data else {
            throw SafariApprovalVault.Error.keychainFailure(
                status == errSecSuccess ? errSecDecode : status
            )
        }
        defer { key.resetBytes(in: 0..<key.count) }
        return SecretBytes(copying: key)
    }

    func availability(
        identities: [SafariApprovalKeyIdentity]
    ) -> [SafariApprovalKeyIdentity: SafariApprovalKeyAvailability] {
        guard !identities.isEmpty else { return [:] }
        let context = LAContext()
        context.interactionNotAllowed = true
        if identities.count == 1, let identity = identities.first {
            return [identity: availability(identity: identity, context: context)]
        }
        var selectors = [SafariApprovalKeyIdentity: String]()
        do {
            for identity in identities {
                selectors[identity] = try identity.keychainAccount()
            }
        } catch {
            return identities.reduce(into: [:]) {
                $0[$1] = .unavailable(errSecParam)
            }
        }
        let query = Self.inventoryQuery(context: context)
        var item: CFTypeRef?
        switch copyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            guard let attributes = item as? [[String: Any]] else {
                return selectors.mapValues { _ in .unavailable(errSecDecode) }
            }
            let accounts = attributes.compactMap { $0[kSecAttrAccount as String] as? String }
            guard accounts.count == attributes.count else {
                return selectors.mapValues { _ in .unavailable(errSecDecode) }
            }
            let available = Set(accounts)
            return selectors.mapValues { available.contains($0) ? .present : .missing }
        case errSecInteractionNotAllowed:
            return identities.reduce(into: [:]) { result, identity in
                result[identity] = availability(identity: identity, context: context)
            }
        case errSecItemNotFound:
            return selectors.mapValues { _ in .missing }
        case let status:
            return selectors.mapValues { _ in .unavailable(status) }
        }
    }

    private func availability(
        identity: SafariApprovalKeyIdentity,
        context: LAContext
    ) -> SafariApprovalKeyAvailability {
        guard let query = try? Self.availabilityQuery(identity: identity, context: context)
        else { return .unavailable(errSecParam) }
        var item: CFTypeRef?
        switch copyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            return .present
        case errSecInteractionNotAllowed:
            return .authenticationRequired
        case errSecItemNotFound:
            return .missing
        case let status:
            return .unavailable(status)
        }
    }

    func removeAll() throws {
        let status = delete(Self.commonQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SafariApprovalVault.Error.keychainFailure(status)
        }
    }

    static var commonQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func baseQuery(identity: SafariApprovalKeyIdentity) throws -> [String: Any] {
        var query = commonQuery
        query[kSecAttrAccount as String] = try identity.keychainAccount()
        return query
    }

    static func loadQuery(
        identity: SafariApprovalKeyIdentity,
        context: LAContext
    ) throws -> [String: Any] {
        var query = try baseQuery(identity: identity)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    static func availabilityQuery(
        identity: SafariApprovalKeyIdentity,
        context: LAContext
    ) throws -> [String: Any] {
        var query = try baseQuery(identity: identity)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    static func inventoryQuery(context: LAContext) -> [String: Any] {
        var query = commonQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

}

final class SafariApprovalVault: Sendable {

    final class CoordinationLease: Sendable {
        fileprivate let owner: ObjectIdentifier
        private let lock: CrossProcessFileLock
        private let active = Mutex(true)

        fileprivate init(
            owner: ObjectIdentifier,
            lock: CrossProcessFileLock
        ) {
            self.owner = owner
            self.lock = lock
        }

        fileprivate var isActive: Bool {
            active.withLock { $0 }
        }

        func release() {
            let shouldRelease = active.withLock { active in
                guard active else { return false }
                active = false
                return true
            }
            if shouldRelease { lock.release() }
        }

        deinit {
            release()
        }
    }

    private final class SigningSource: WalletSigningSource {
        private struct State {
            weak var vault: SafariApprovalVault?
        }

        let approvedAccount: WalletAccountDescriptor
        var commit: WalletSigningCommit {
            .vault { [weak self] in
                await self?.acquireCommitLease()
            }
        }
        private let snapshotData: Data
        private let keyIdentity: SafariApprovalKeyIdentity
        private let signer: UnlockedAccountSigner
        private let state: Mutex<State>

        init(
            vault: SafariApprovalVault,
            snapshotData: Data,
            keyIdentity: SafariApprovalKeyIdentity,
            signer: UnlockedAccountSigner
        ) {
            approvedAccount = keyIdentity.account
            self.snapshotData = snapshotData
            self.keyIdentity = keyIdentity
            self.signer = signer
            state = Mutex(State(vault: vault))
        }

        func isCurrent() -> Bool {
            guard let vault = state.withLock({ $0.vault }),
                  vault.isCurrent(snapshotData, keyIdentity: keyIdentity) else { return false }
            return state.withLock { $0.vault === vault }
        }

        @MainActor
        func sign(_ operation: ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> {
            guard state.withLock({ $0.vault != nil }) else {
                return .failure(.authorizationUnavailable)
            }
            return await signer.sign(operation, validating: self)
        }

        func retireSigningMaterial() {
            signer.invalidate()
        }

        @MainActor
        private func acquireCommitLease() async -> WalletExecutionLease? {
            guard !Task.isCancelled, let vault = state.withLock({ $0.vault }) else { return nil }
            let lease = await vault.executionLease(ifCurrent: snapshotData, keyIdentity: keyIdentity)
            guard !Task.isCancelled, state.withLock({ $0.vault === vault }) else {
                lease?.release()
                return nil
            }
            return lease
        }

        func invalidate() {
            state.withLock { $0.vault = nil }
            signer.invalidate()
        }

        deinit {
            invalidate()
        }
    }

    struct Publication: Equatable {
        let generation: UUID
        let envelopeDigest: Data
        let sourceMAC: Data
    }

    struct PublicationSize: Equatable, Sendable {
        let sourceBytes: Int
        let envelopeBytes: Int

        var fitsCapacity: Bool {
            sourceBytes <= SafariApprovalVault.maximumEnvelopeBytes && envelopeBytes <= SafariApprovalVault.maximumEnvelopeBytes
        }

        func doesNotExceed(_ other: Self) -> Bool {
            sourceBytes <= other.sourceBytes && envelopeBytes <= other.envelopeBytes
        }
    }

    enum PublicationStatus: Equatable {
        case current
        case stale
        case unavailable(OSStatus)
    }

    enum Error: Swift.Error, Equatable {
        case unavailable
        case invalidEnvelope
        case invalidCatalog
        case invalidKey
        case payloadTooLarge
        case keychainFailure(OSStatus)
        case authenticationFailed
    }

    private struct Header: Codable, Equatable {
        let version: Int
        let generation: UUID
    }

    private struct Envelope: Codable, Equatable {
        let version: Int
        let generation: UUID
        let header: Data
        let catalog: Data
        let excludedWalletIDs: [String]
        let accounts: [EncryptedAccount]
    }

    private struct EncryptedAccount: Codable, Equatable {
        let account: WalletAccountDescriptor
        let nonce: Data
        let ciphertext: Data
        let tag: Data
    }

    private struct AccountBinding: Encodable {
        let domain = "org.lil.wallet.safari-approval.account.v1"
        let header: Data
        let catalogDigest: Data
        let account: WalletAccountDescriptor
    }

    private struct EnvelopeRecord {
        let envelope: Envelope
        let data: Data
        let catalog: ValidatedWalletAccountCatalog
        let catalogDigest: Data

        var keyIdentities: [SafariApprovalKeyIdentity] {
            envelope.accounts.map {
                SafariApprovalKeyIdentity(generation: envelope.generation, account: $0.account)
            }
        }
    }

    private struct AccountKey {
        let identity: SafariApprovalKeyIdentity
        let data: SecretBytes

        mutating func resetSecret() {
            data.invalidate()
        }
    }

    private struct SourceFingerprint: Encodable {
        let catalog: Data
        var password: Data
        var wallets: [SafariApprovalWalletRecord]

        mutating func resetSecrets() {
            password.resetBytes(in: 0..<password.count)
            password.removeAll(keepingCapacity: false)
            for index in wallets.indices {
                wallets[index].storedKeyJSON.resetBytes(
                    in: 0..<wallets[index].storedKeyJSON.count
                )
            }
            wallets.removeAll(keepingCapacity: false)
        }
    }

    static let envelopeVersion = 1
    static let maximumEnvelopeBytes = 8 * 1_024 * 1_024
    static let coordinationLockTimeoutNanoseconds: UInt64 = 5_000_000_000

    typealias Authentication = @Sendable (SafariApprovalAuthenticationContext, LAPolicy, String) async -> Bool
    typealias CanEvaluateAuthentication = @Sendable (LAContext, LAPolicy) -> Bool
    typealias RandomKey = @Sendable () throws -> SecretBytes

    struct FileIO: Sendable {
        var replace: @Sendable (Data, URL) throws -> Void
        var readSnapshot: @Sendable (URL, Int) -> RegularFileSnapshotReader.Result = { url, maximumBytes in
            DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent())
                .readSnapshot(at: url, maximumBytes: maximumBytes)
        }
        var readDurableSnapshot: @Sendable (URL, Int) -> RegularFileSnapshotReader.Result = { url, maximumBytes in
            DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent())
                .readDurableSnapshot(at: url, maximumBytes: maximumBytes)
        }

        static let live = Self(replace: { data, url in
            try DurableProfilePersistence(directoryBoundary: url.deletingLastPathComponent())
                .replace(data, at: url)
        })
    }

    private let fileURL: URL?
    private let keyStore: SafariApprovalKeyStoring
    private let authentication: Authentication
    private let canEvaluateAuthentication: CanEvaluateAuthentication
    private let randomKey: RandomKey
    private let fileIO: FileIO
    private let coordinationLockURL: URL?
    private let clock: @Sendable () -> Date
    private let hooks: AuthorityExecutionHooks
    private let lock = Mutex(())

    init(
        fileURL: URL? = SharedDefaults.containerURL?.appendingPathComponent(
            "SafariApprovalVault.v1",
            isDirectory: false
        ),
        keyStore: SafariApprovalKeyStoring = SafariApprovalKeychainStore(),
        canEvaluateAuthentication: @escaping CanEvaluateAuthentication = {
            $0.canEvaluatePolicy($1, error: nil)
        },
        authentication: @escaping Authentication = {
            await $0.evaluate(policy: $1, reason: $2)
        },
        randomKey: @escaping RandomKey = { try SafariApprovalVault.makeRandomKey() },
        fileIO: FileIO = .live,
        clock: @escaping @Sendable () -> Date = Date.init,
        hooks: AuthorityExecutionHooks = .none
    ) {
        self.fileURL = fileURL
        self.keyStore = keyStore
        self.canEvaluateAuthentication = canEvaluateAuthentication
        self.authentication = authentication
        self.randomKey = randomKey
        self.fileIO = fileIO
        self.clock = clock
        self.hooks = hooks
        coordinationLockURL = fileURL?.appendingPathExtension(
            "coordination-lock"
        )
    }

    fileprivate struct AuthenticatedSource {
        let snapshot: SafariApprovalSourceSnapshot
        let catalogData: Data
        let sourceMAC: Data

        init(_ snapshot: SafariApprovalSourceSnapshot, integrityKey: SecretBytes) throws {
            guard snapshot.catalog.isValid else { throw Error.invalidCatalog }
            guard integrityKey.count == 32 else { throw Error.invalidKey }
            self.snapshot = snapshot
            let catalogData = try snapshot.catalog.canonicalData()
            self.catalogData = catalogData
            sourceMAC = try SafariApprovalVault.sourceAuthenticationCode(
                source: snapshot, catalogData: catalogData, integrityKey: integrityKey
            )
        }
    }

    @discardableResult
    func publish(
        source: SafariApprovalSourceSnapshot,
        integrityKey: SecretBytes,
        coordinationLease: CoordinationLease? = nil,
        activity: SafariApprovalReconciliationActivity? = nil
    ) throws -> Publication {
        try publish(coordinationLease: coordinationLease, activity: activity) {
            try AuthenticatedSource(source, integrityKey: integrityKey)
        }
    }

    fileprivate func publish(
        coordinationLease: CoordinationLease?,
        activity: SafariApprovalReconciliationActivity?,
        preparing: () throws -> AuthenticatedSource
    ) throws -> Publication {
        let publication = try withCoordination(coordinationLease) {
            try activity?.checkCancellation()
            return try publishCoordinated(preparing(), activity: activity)
        }
        hooks.event(.init(.vaultPublication, generation: publication.generation))
        return publication
    }

    private func publishCoordinated(
        _ prepared: AuthenticatedSource,
        activity: SafariApprovalReconciliationActivity?
    ) throws -> Publication {
        try activity?.checkCancellation()
        let source = prepared.snapshot
        let catalogData = prepared.catalogData
        let generation = UUID()
        guard try Self.maximumEncodedEnvelopeSize(catalog: source.catalog, catalogData: catalogData) <= Self.maximumEnvelopeBytes else {
            throw Error.payloadTooLarge
        }
        let header = Header(
            version: Self.envelopeVersion,
            generation: generation
        )
        let headerData = try Self.canonicalEncoder().encode(header)
        let catalogDigest = Self.digest(catalogData)
        guard !source.password.isEmpty,
              let wallets = WalletSnapshotValidation.wallets(
                  catalog: source.catalog,
                  walletRecords: source.wallets.map {
                      (id: $0.walletID, data: $0.storedKeyJSON)
                  }
              ) else { throw Error.invalidCatalog }

        var accounts = [EncryptedAccount]()
        accounts.reserveCapacity(source.catalog.accounts.count)
        var keys = [AccountKey]()
        keys.reserveCapacity(source.catalog.accounts.count)
        defer {
            for index in keys.indices { keys[index].resetSecret() }
        }
        var nonces = Set<Data>()
        var excludedWalletIDs = Set<String>()
        for wallet in wallets {
            let firstKey = keys.count
            let result = try WalletSnapshotValidation.visitOwnedAccountKeys(
                wallet,
                password: source.password,
                checkCancellation: { try activity?.checkCancellation() },
                visit: { account, privateKey in
                    try activity?.checkCancellation()
                    let descriptor = WalletAccountDescriptor(walletID: wallet.id, account: account)
                    let key = try self.randomKey()
                    var transferred = false
                    defer { if !transferred { key.invalidate() } }
                    guard key.count == 32 else { throw Error.invalidKey }
                    try activity?.checkCancellation()
                    let aad = try self.authenticatedData(
                        header: headerData,
                        catalogDigest: catalogDigest,
                        account: descriptor
                    )
                    let sealed = try privateKey.withTemporaryData { plaintext in
                        try key.withTemporaryData {
                            try AES.GCM.seal(plaintext, using: SymmetricKey(data: $0), authenticating: aad)
                        }
                    }
                    let nonce = sealed.nonce.withUnsafeBytes { Data($0) }
                    guard nonces.insert(nonce).inserted else { throw Error.invalidEnvelope }
                    accounts.append(EncryptedAccount(
                        account: descriptor,
                        nonce: nonce,
                        ciphertext: sealed.ciphertext,
                        tag: sealed.tag
                    ))
                    keys.append(AccountKey(
                        identity: SafariApprovalKeyIdentity(generation: generation, account: descriptor),
                        data: key
                    ))
                    transferred = true
                }
            )
            switch result {
            case .verified: break
            case .unreadable, .overBudget, .ownershipMismatch:
                guard activity != nil else { throw Error.invalidCatalog }
                for index in firstKey..<keys.count { keys[index].resetSecret() }
                keys.removeSubrange(firstKey...)
                accounts.removeSubrange(firstKey...)
                excludedWalletIDs.insert(wallet.id)
            }
        }
        try activity?.checkCancellation()
        guard accounts.map(\.account) == source.catalog.accounts.filter({ !excludedWalletIDs.contains($0.walletID) }) else {
            throw Error.invalidCatalog
        }
        let envelope = Envelope(
            version: header.version,
            generation: header.generation,
            header: headerData,
            catalog: catalogData,
            excludedWalletIDs: excludedWalletIDs.sorted(),
            accounts: accounts
        )
        let envelopeData = try Self.canonicalEncoder().encode(envelope)
        guard envelopeData.count <= Self.maximumEnvelopeBytes else {
            throw Error.payloadTooLarge
        }
        guard let fileURL else { throw Error.unavailable }

        return try commitPublication(
            envelope: envelope,
            envelopeData: envelopeData,
            keys: keys,
            sourceMAC: prepared.sourceMAC,
            fileURL: fileURL,
            activity: activity
        )
    }

    private func commitPublication(
        envelope: Envelope,
        envelopeData: Data,
        keys: [AccountKey],
        sourceMAC: Data,
        fileURL: URL,
        activity: SafariApprovalReconciliationActivity?
    ) throws -> Publication {
        func withActive(_ operation: () throws -> Void) throws {
            if let activity { try activity.withActive(operation) }
            else { try operation() }
        }
        let generation = envelope.generation
        return try withLock {
            try withActive { try writeTombstoneLocked() }
            var committed = false
            defer {
                if !committed {
                    try? withActive {
                        try? writeTombstoneLocked()
                        try? deleteAllKeysLocked()
                    }
                }
            }
            try withActive { try deleteAllKeysLocked() }
            for key in keys {
                try withActive {
                    do {
                        try keyStore.store(key.data, identity: key.identity)
                    } catch {
                        SafariApprovalDiagnostics.record("store approval key", error: error)
                        throw error
                    }
                }
            }
            try activity?.checkCancellation()
            let availability = publicationKeyAvailability(identities: keys.map(\.identity))
            try activity?.checkCancellation()
            switch availability {
            case .present, .authenticationRequired:
                break
            case .missing:
                throw Error.unavailable
            case .unavailable(let status):
                throw Error.keychainFailure(status)
            }
            try withActive {
                do {
                    try fileIO.replace(envelopeData, fileURL)
                } catch {
                    SafariApprovalDiagnostics.record("write envelope", error: error)
                    throw Error.unavailable
                }
                guard let record = loadEnvelopeRecordLocked(requiringDurability: false),
                      record.data == envelopeData,
                      record.envelope == envelope else {
                    SafariApprovalDiagnostics.record(
                        "verify envelope",
                        error: Error.invalidEnvelope
                    )
                    throw Error.unavailable
                }
                committed = true
            }
            return Publication(
                generation: generation,
                envelopeDigest: Self.digest(envelopeData),
                sourceMAC: sourceMAC
            )
        }
    }

    func reviewCatalog() -> WalletReviewCatalog? {
        withLock {
            guard let record = loadEnvelopeRecordLocked() else { return nil }
            return reviewCatalog(in: record)
        }
    }

    func approvalCatalog() -> WalletReviewCatalog? {
        withLock {
            guard let record = loadEnvelopeRecordLocked() else { return nil }
            return approvalCatalog(in: record)
        }
    }

    func accountAvailabilityLease(
        for accounts: Set<WalletAccountDescriptor>,
        coordinationLease: CoordinationLease
    ) -> WalletAccountAvailabilityLease? {
        guard coordinationLease.owner == ObjectIdentifier(self),
              !Task.isCancelled, coordinationLease.isActive,
              let record = loadEnvelopeRecordLocked(),
              accounts.isSubset(of: Set(record.envelope.accounts.map(\.account))),
              !Task.isCancelled, coordinationLease.isActive else { return nil }
        let identities = accounts.map { SafariApprovalKeyIdentity(generation: record.envelope.generation, account: $0) }
        return WalletAccountAvailabilityLease(validate: { [self] in
            for identity in identities {
                guard !Task.isCancelled, coordinationLease.isActive,
                      keyStore.availability(identities: [identity])[identity]?
                        .permitsPublishedEnvelope == true else { return false }
            }
            return coordinationLease.isActive
        }, release: { coordinationLease.release() })
    }

    private func reviewCatalog(in record: EnvelopeRecord) -> WalletReviewCatalog? {
        let catalog = approvalCatalog(in: record)
        return record.envelope.accounts.isEmpty || !catalog.orderedAccounts.isEmpty ? catalog : nil
    }

    private func approvalCatalog(in record: EnvelopeRecord) -> WalletReviewCatalog {
        let identities = record.keyIdentities
        let availability = identities.isEmpty ? [:] : keyStore.availability(identities: identities)
        let accounts = identities.filter {
            availability[$0]?.permitsPublishedEnvelope == true
        }.map(\.account.specificAccount)
        return WalletReviewCatalog(
            identity: WalletCatalogIdentity(
                generation: record.envelope.generation,
                catalogData: record.catalog.data
            ),
            orderedAccounts: accounts,
            knownAccounts: Set(record.catalog.catalog.accounts)
        )
    }

    private func publicationKeyAvailability(
        identities: [SafariApprovalKeyIdentity]
    ) -> SafariApprovalKeyAvailability {
        guard !identities.isEmpty else { return .present }
        let availability = keyStore.availability(identities: identities)
        var missing = false
        var requiresAuthentication = false
        for identity in identities {
            switch availability[identity] ?? .unavailable(errSecDecode) {
            case .present:
                break
            case .authenticationRequired:
                requiresAuthentication = true
            case .missing:
                missing = true
            case .unavailable(let status):
                return .unavailable(status)
            }
        }
        if missing { return .missing }
        return requiresAuthentication ? .authenticationRequired : .present
    }

    func publicationStatus(
        source: SafariApprovalSourceSnapshot,
        expectedGeneration: UUID,
        expectedEnvelopeDigest: Data,
        expectedSourceMAC: Data,
        integrityKey: SecretBytes
    ) -> PublicationStatus {
        guard let prepared = try? AuthenticatedSource(source, integrityKey: integrityKey),
              prepared.sourceMAC == expectedSourceMAC else { return .stale }
        return publicationStatus(
            prepared,
            expectedGeneration: expectedGeneration, expectedEnvelopeDigest: expectedEnvelopeDigest
        )
    }

    fileprivate func publicationStatus(
        _ prepared: AuthenticatedSource,
        expectedGeneration: UUID, expectedEnvelopeDigest: Data
    ) -> PublicationStatus {
        return withLock {
            guard let record = loadEnvelopeRecordLocked() else { return .stale }
            let envelope = record.envelope
            guard envelope.generation == expectedGeneration,
                  envelope.catalog == prepared.catalogData,
                  Set(envelope.excludedWalletIDs) == prepared.snapshot.unavailableWalletIDs,
                  Self.digest(record.data) == expectedEnvelopeDigest else {
                return .stale
            }
            switch publicationKeyAvailability(identities: record.keyIdentities) {
            case .present, .authenticationRequired:
                return .current
            case .missing:
                return .stale
            case .unavailable(let status):
                return .unavailable(status)
            }
        }
    }

    @concurrent
    func unlockResult(
        reason: String,
        cancelTitle: String,
        scope: WalletSigningScope
    ) async -> WalletUnlockResult {
        let approvedAccount = scope.approvedAccount
        guard !Task.isCancelled,
              clock() < scope.signingDeadline,
              approvedAccount.isValid,
              let record = withLock({ loadEnvelopeRecordLocked() }),
              let encryptedAccount = record.envelope.accounts.first(where: {
                  $0.account == approvedAccount
              }) else {
            return .unavailable
        }
        let envelope = record.envelope
        let snapshotData = record.data
        let keyIdentity = SafariApprovalKeyIdentity(
            generation: envelope.generation,
            account: approvedAccount
        )
        guard keyStore.availability(identities: [keyIdentity])[keyIdentity]?
            .permitsPublishedEnvelope == true else { return .unavailable }

        let context = SafariApprovalAuthenticationContext()
        return await withTaskCancellationHandler {
            context.read { $0.localizedCancelTitle = cancelTitle }
            guard context.read({ canEvaluateAuthentication($0, .deviceOwnerAuthentication) }) else {
                return .unavailable
            }
            do { try await hooks.checkpoint(.beforeAuthentication, AuthorityExecutionContext.current) }
            catch { return .canceled }
            let authenticated = await authentication(
                context,
                .deviceOwnerAuthentication,
                reason
            )
            hooks.event(.init(.authenticationCompleted, handle: scope.handle, succeeded: authenticated))
            guard authenticated else { return .canceled }

            guard let unlocked = unlockAccount(
                encryptedAccount,
                in: record,
                context: context,
                scope: scope
            ) else { return .unavailable }
            let source = SigningSource(
                vault: self,
                snapshotData: snapshotData,
                keyIdentity: keyIdentity,
                signer: unlocked.signer
            )
            guard source.isCurrent(),
                  !Task.isCancelled,
                  clock() < scope.signingDeadline else {
                source.invalidate()
                return .unavailable
            }
            let preparation = WalletSigningPreparation(source: source, scope: scope, clock: clock)
            return .unlocked(catalog: unlocked.catalog, preparation: preparation)
        } onCancel: {
            context.invalidate()
        }
    }

    private func unlockAccount(
        _ encryptedAccount: EncryptedAccount,
        in record: EnvelopeRecord,
        context: SafariApprovalAuthenticationContext,
        scope: WalletSigningScope
    ) -> (catalog: WalletReviewCatalog, signer: UnlockedAccountSigner)? {
        guard !Task.isCancelled,
              clock() < scope.signingDeadline else { return nil }
        let envelope = record.envelope
        let approvedAccount = scope.approvedAccount
        let key: SecretBytes
        do {
            let identity = SafariApprovalKeyIdentity(generation: envelope.generation, account: approvedAccount)
            key = try context.read { try keyStore.load(identity: identity, context: $0) }
            hooks.event(.init(.protectedKeyRead, handle: scope.handle, account: approvedAccount, generation: envelope.generation))
        } catch {
            SafariApprovalDiagnostics.record("load approval key", error: error)
            return nil
        }
        defer { key.invalidate() }
        guard key.count == 32,
              !Task.isCancelled,
              clock() < scope.signingDeadline else { return nil }

        guard let sealed = try? AES.GCM.SealedBox(
                  nonce: AES.GCM.Nonce(data: encryptedAccount.nonce),
                  ciphertext: encryptedAccount.ciphertext,
                  tag: encryptedAccount.tag
              ),
              let aad = try? authenticatedData(
                  header: envelope.header,
                  catalogDigest: record.catalogDigest,
                  account: approvedAccount
              ) else { return nil }
        guard var decrypted = try? key.withTemporaryData({
            try AES.GCM.open(sealed, using: SymmetricKey(data: $0), authenticating: aad)
        }) else {
            return nil
        }
        defer { decrypted.resetBytes(in: 0..<decrypted.count) }
        guard decrypted.count == 32,
              !Task.isCancelled,
              clock() < scope.signingDeadline,
              let privateKey = WalletPrivateKey(taking: SecretBytes(copying: decrypted)),
              let signer = UnlockedAccountSigner(
                  approvedAccount: approvedAccount,
                  taking: privateKey
              ) else { return nil }
        guard let catalog = reviewCatalog(in: record),
              catalog.specificAccount(descriptor: approvedAccount) != nil else {
            signer.invalidate()
            return nil
        }
        return (catalog, signer)
    }

    func clear(coordinationLease: CoordinationLease? = nil) throws {
        try withCoordination(coordinationLease) {
            try withLock {
                try writeTombstoneLocked()
                try deleteAllKeysLocked()
            }
        }
    }

    func markUnavailable(
        coordinationLease: CoordinationLease? = nil
    ) throws {
        try withCoordination(coordinationLease) {
            try withLock { try writeTombstoneLocked() }
        }
    }

    fileprivate enum Retirement {
        struct VerifiedPublication {
            let envelopeDigest: Data
            let unresolvedWalletIDs: Set<String>
        }

        case stale(verifiedDigest: Data?)
        case affected(WalletSourceChange, verified: VerifiedPublication? = nil)
    }

    fileprivate func retire(_ reason: Retirement, coordinationLease: CoordinationLease) throws -> Bool {
        try withCoordination(coordinationLease) {
            try withLock {
                guard let fileURL else { throw Error.unavailable }
                switch fileIO.readSnapshot(fileURL, Self.maximumEnvelopeBytes) {
                case .data(let data) where !data.isEmpty:
                    switch reason {
                    case .stale(let digest):
                        if let digest, digest == Self.digest(data) { return false }
                    case .affected(let change, let verified):
                        let affected: WalletSourceChange
                        if let verified, verified.envelopeDigest == Self.digest(data) {
                            affected = .wallets(verified.unresolvedWalletIDs)
                        } else {
                            affected = change
                        }
                        if affected.isEmpty { return false }
                        if !affected.affectsAllWallets, let record = decodeEnvelopeRecord(data),
                           !record.envelope.accounts.contains(where: { affected.walletIDs.contains($0.account.walletID) }) {
                            return false
                        }
                    }
                case .missing, .data:
                    if case .stale = reason { return false }
                    try deleteAllKeysLocked()
                    return false
                default: break
                }
                do { try writeTombstoneLocked() }
                catch {
                    try? deleteAllKeysLocked()
                    throw error
                }
                try deleteAllKeysLocked()
                return true
            }
        }
    }

    func deleteAllKeys(
        coordinationLease: CoordinationLease? = nil
    ) throws {
        try withCoordination(coordinationLease) {
            try withLock { try deleteAllKeysLocked() }
        }
    }

    private func deleteAllKeysLocked() throws {
        do {
            try keyStore.removeAll()
        } catch {
            SafariApprovalDiagnostics.record("delete approval keys", error: error)
            throw error
        }
    }

    func acquireCoordinationLease(
        timeoutNanoseconds: UInt64 =
            SafariApprovalVault.coordinationLockTimeoutNanoseconds
    ) throws -> CoordinationLease {
        let coordinationLock = CrossProcessFileLock(
            fileURL: coordinationLockURL,
            directoryBoundary: fileURL?.deletingLastPathComponent()
        )
        try coordinationLock.acquire(
            timeoutNanoseconds: timeoutNanoseconds,
            pollNanoseconds: 10_000_000
        )
        return CoordinationLease(
            owner: ObjectIdentifier(self),
            lock: coordinationLock
        )
    }

    func tryAcquireCoordinationLease() throws -> CoordinationLease? {
        let coordinationLock = CrossProcessFileLock(
            fileURL: coordinationLockURL,
            directoryBoundary: fileURL?.deletingLastPathComponent()
        )
        guard try coordinationLock.tryAcquire() else { return nil }
        return CoordinationLease(
            owner: ObjectIdentifier(self),
            lock: coordinationLock
        )
    }

    private func writeTombstoneLocked() throws {
        guard let fileURL else { throw Error.unavailable }
        do {
            try fileIO.replace(Data(), fileURL)
        } catch {
            SafariApprovalDiagnostics.record("write tombstone", error: error)
            throw Error.unavailable
        }
        guard readEnvelopeData(at: fileURL)?.isEmpty == true else { throw Error.unavailable }
    }

    private func loadEnvelopeRecordLocked(requiringDurability: Bool = true) -> EnvelopeRecord? {
        guard let fileURL,
              let data = readEnvelopeData(at: fileURL, requiringDurability: requiringDurability) else { return nil }
        return decodeEnvelopeRecord(data)
    }

    private func decodeEnvelopeRecord(_ data: Data) -> EnvelopeRecord? {
        guard !data.isEmpty,
              data.count <= Self.maximumEnvelopeBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.version == Self.envelopeVersion,
              let header = try? JSONDecoder().decode(
                  Header.self,
                  from: envelope.header
              ),
              header.version == envelope.version,
              header.generation == envelope.generation,
              (try? Self.canonicalEncoder().encode(header)) == envelope.header,
              envelope.catalog.count <= Self.maximumEnvelopeBytes,
              let catalog = ValidatedWalletAccountCatalog(data: envelope.catalog),
              envelope.excludedWalletIDs.count <= catalog.catalog.accounts.count else { return nil }
        let excluded = Set(envelope.excludedWalletIDs)
        guard envelope.excludedWalletIDs == excluded.sorted(),
              excluded.isSubset(of: Set(catalog.catalog.accounts.map(\.walletID))),
              envelope.accounts.map(\.account) == catalog.catalog.accounts.filter({ !excluded.contains($0.walletID) }),
              envelope.accounts.allSatisfy({
                  $0.nonce.count == 12 && $0.ciphertext.count == 32 && $0.tag.count == 16
              }),
              Set(envelope.accounts.map(\.nonce)).count == envelope.accounts.count
        else { return nil }
        return EnvelopeRecord(
            envelope: envelope,
            data: data,
            catalog: catalog,
            catalogDigest: Self.digest(catalog.data)
        )
    }

    private func readEnvelopeData(at fileURL: URL, requiringDurability: Bool = false) -> Data? {
        let snapshot = requiringDurability
            ? fileIO.readDurableSnapshot(fileURL, Self.maximumEnvelopeBytes)
            : fileIO.readSnapshot(fileURL, Self.maximumEnvelopeBytes)
        guard case .data(let data) = snapshot,
              data.count <= Self.maximumEnvelopeBytes else { return nil }
        return data
    }

    private func isCurrent(
        _ snapshotData: Data,
        keyIdentity: SafariApprovalKeyIdentity
    ) -> Bool {
        withLock {
            fileURL.flatMap { readEnvelopeData(at: $0, requiringDurability: true) } == snapshotData &&
                keyStore.availability(identities: [keyIdentity])[keyIdentity]?
                    .permitsPublishedEnvelope == true
        }
    }

    @concurrent
    private func executionLease(
        ifCurrent snapshotData: Data,
        keyIdentity: SafariApprovalKeyIdentity
    ) async -> WalletExecutionLease? {
        let coordinationLock = CrossProcessFileLock(
            fileURL: coordinationLockURL, directoryBoundary: fileURL?.deletingLastPathComponent()
        )
        let deadline = ContinuousClock.now + .nanoseconds(
            Int64(Self.coordinationLockTimeoutNanoseconds)
        )
        do {
            while true {
                try Task.checkCancellation()
                if try coordinationLock.tryAcquire() { break }
                guard ContinuousClock.now < deadline else { return nil }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            return nil
        }
        guard isCurrent(snapshotData, keyIdentity: keyIdentity) else {
            coordinationLock.release()
            return nil
        }
        return WalletExecutionLease {
            coordinationLock.release()
        }
    }

    private func withCoordination<Result>(
        _ suppliedLease: CoordinationLease?,
        operation: () throws -> Result
    ) throws -> Result {
        if let suppliedLease {
            guard suppliedLease.owner == ObjectIdentifier(self),
                  suppliedLease.isActive else { throw Error.unavailable }
            return try operation()
        }
        let acquiredLease: CoordinationLease
        do {
            acquiredLease = try acquireCoordinationLease()
        } catch {
            throw Error.unavailable
        }
        defer { acquiredLease.release() }
        return try operation()
    }

    private func withLock<Result>(_ operation: () throws -> Result) rethrows -> Result {
        try lock.withLock { _ in try operation() }
    }

    private static func canonicalEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func authenticatedData(
        header: Data,
        catalogDigest: Data,
        account: WalletAccountDescriptor
    ) throws -> Data {
        try Self.canonicalEncoder().encode(AccountBinding(
            header: header,
            catalogDigest: catalogDigest,
            account: account
        ))
    }

    fileprivate static func sourceAuthenticationCode(
        source: SafariApprovalSourceSnapshot,
        catalogData: Data,
        integrityKey: SecretBytes
    ) throws -> Data {
        try source.password.withTemporaryData { password in
            var fingerprint = SourceFingerprint(catalog: catalogData, password: password, wallets: source.wallets)
            defer { fingerprint.resetSecrets() }
            var data = try canonicalEncoder().encode(fingerprint)
            defer { data.resetBytes(in: 0..<data.count) }
            guard data.count <= maximumEnvelopeBytes else { throw Error.payloadTooLarge }
            return try authenticationCode(for: data, key: integrityKey)
        }
    }

    static func publicationSize(source: SafariApprovalSourceSnapshot) throws -> PublicationSize {
        let catalogData = try source.catalog.canonicalData()
        let sourceBytes: Int
        do {
            let projection = SourceFingerprint(catalog: catalogData, password: Data(), wallets: source.wallets)
            var data = try canonicalEncoder().encode(projection)
            defer { data.resetBytes(in: 0..<data.count) }
            sourceBytes = try data.count + source.password.withUnsafeBytes(escapedBase64Length)
        }
        return try PublicationSize(
            sourceBytes: sourceBytes,
            envelopeBytes: maximumEncodedEnvelopeSize(catalog: source.catalog, catalogData: catalogData)
        )
    }

    private static func escapedBase64Length(_ bytes: UnsafeRawBufferPointer) -> Int {
        var length = (bytes.count + 2) / 3 * 4
        // JSONEncoder escapes each Base64 slash. Count sextets equal to 63 without encoding the credential.
        for index in stride(from: 0, to: bytes.count, by: 3) {
            let first = Int(bytes[index])
            let second = index + 1 < bytes.count ? Int(bytes[index + 1]) : 0
            let third = index + 2 < bytes.count ? Int(bytes[index + 2]) : 0
            let block = (first << 16) | (second << 8) | third
            for shift in stride(from: 0, to: 24, by: 6) where ((block >> shift) & 63) == 63 {
                length += 1
            }
        }
        return length
    }

    private static func maximumEncodedEnvelopeSize(catalog: WalletAccountCatalog, catalogData: Data) throws -> Int {
        let generation = UUID()
        let header = Header(version: envelopeVersion, generation: generation)
        let encoder = canonicalEncoder()
        let envelope = Envelope(
            version: envelopeVersion, generation: generation,
            header: try encoder.encode(header), catalog: catalogData,
            excludedWalletIDs: [], accounts: []
        )
        let emptySize = try encoder.encode(envelope).count
        guard let first = catalog.accounts.first else { return emptySize }
        // The catalog already encodes all descriptors with their separators. Each encrypted wrapper has fixed worst-case overhead.
        let descriptors = catalogData.count - (try WalletAccountCatalog(accounts: []).canonicalData().count)
        let sample = EncryptedAccount(account: first, nonce: Data(repeating: .max, count: 12),
                                      ciphertext: Data(repeating: .max, count: 32), tag: Data(repeating: .max, count: 16))
        let overhead = try encoder.encode(sample).count - encoder.encode(first).count
        return emptySize + descriptors + catalog.accounts.count * overhead
    }

    fileprivate static func makeRandomKey() throws -> SecretBytes {
        try SecretBytes(count: 32) { bytes in
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!) == errSecSuccess else {
                throw Error.invalidKey
            }
        }
    }

    private static func digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private static func authenticationCode(for data: Data, key: SecretBytes) throws -> Data {
        try key.withUnsafeBytes { keyBytes in
            var result = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
            data.withUnsafeBytes { bytes in
                result.withUnsafeMutableBytes { output in
                    CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), keyBytes.baseAddress, keyBytes.count,
                        bytes.baseAddress, bytes.count, output.baseAddress!)
                }
            }
            return result
        }
    }
}

#if os(iOS) || os(visionOS)
private final class VaultProtectedDataObservation: Sendable {
    private let center: NotificationCenter
    private let token: Mutex<NSObjectProtocol?>

    init(center: NotificationCenter, name: Notification.Name, action: @escaping @Sendable () -> Void) {
        self.center = center
        token = Mutex(center.addObserver(forName: name, object: nil, queue: nil) { _ in action() })
    }

    deinit {
        token.withLock { token in
            if let token { center.removeObserver(token) }
            token = nil
        }
    }
}
#endif

#if os(iOS) || os(visionOS)
actor SafariApprovalVaultHost {
    private enum Work: Comparable {
        case retire, retryPublication, publish
    }

    private enum ReconciliationResult {
        case complete, deferred, retryableFailure, retirementPending

        static func failure(_ error: any Error) -> Self {
            switch error {
            case WalletCredentialError.failedToRead(let status), SafariApprovalVault.Error.keychainFailure(let status):
                return status == errSecIO || status == errSecNotAvailable ? .retryableFailure : .deferred
            case WalletsManager.LoadFailure.unavailable, SafariApprovalVault.Error.unavailable:
                return .retryableFailure
            case let error as POSIXError:
                switch error.code {
                case .ENOENT, .EIO, .EACCES, .EAGAIN, .EMFILE, .ENFILE, .ENOSPC:
                    return .retryableFailure
                default:
                    return .deferred
                }
            default:
                return .deferred
            }
        }
    }

    private struct PublicationMetadata: Codable, Sendable {
        let generation: UUID
        let envelopeDigest: Data
        let sourceMAC: Data
    }

    typealias SynchronizeDefaults = @Sendable (any SharedPreferenceStorage) -> Bool
    typealias BackgroundTask = @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

    private final class PublicationStorage: Sendable {
        private let defaults: any SharedPreferenceStorage
        private let synchronizeDefaults: SynchronizeDefaults

        init(defaults: any SharedPreferenceStorage, synchronize: @escaping SynchronizeDefaults) {
            self.defaults = defaults
            synchronizeDefaults = synchronize
        }

        func data() -> Data? {
            return defaults.object(forKey: publicationMetadataKey) as? Data
        }
        func set(_ data: Data) {
            defaults.set(data, forKey: publicationMetadataKey)
        }
        func remove() {
            defaults.removeObject(forKey: publicationMetadataKey)
        }
        func synchronize() -> Bool {
            return synchronizeDefaults(defaults)
        }
    }

    private let vault: SafariApprovalVault
    private let metadata: PublicationStorage
    private let integrityKeyStore: SafariApprovalIntegrityKeyStoring
    private let sourceSnapshot: @Sendable () async throws -> SafariApprovalSourceSnapshot?
    private let notificationCenter: NotificationCenter
    private let waitForReconciliationRetry: @Sendable () async throws -> Void
    private let protectedDataObservation = Mutex<VaultProtectedDataObservation?>(nil)
    private var backgroundTask: BackgroundTask?
    private var reconciliationTask: Task<Void, Never>?
    private var reconciliationRetry: (work: Work, task: Task<Void, Never>)?
    private var isPublishing = false
    private var requestedWork: Work?
    private var retirementRetryAvailable = true
    private let retryOnReload = Mutex(false)
    nonisolated var needsRecovery: Bool { retryOnReload.withLock { $0 } }

    private enum CredentialChange {
        case none
        case observed(at: Data?)

        init(_ change: WalletSourceChange, originalEnvelopeDigest: Data? = nil) {
            self = change.credentialChanged ? .observed(at: originalEnvelopeDigest) : .none
        }

        func union(_ other: Self) -> Self {
            switch (self, other) {
            case (.none, _): other
            case (_, .none): self
            case let (.observed(first), .observed(second)): .observed(at: first == second ? first : nil)
            }
        }
    }

    private struct PendingRetirement {
        let repository: WalletRepository?
        var reported = WalletSourceChange.wallets([])
        var required = WalletSourceChange.wallets([])
        var credentialChange = CredentialChange.none

        var affected: WalletSourceChange { required.union(reported) }

        func union(_ other: Self) -> Self {
            Self(
                repository: repository === other.repository ? repository : nil,
                reported: reported.union(other.reported),
                required: required.union(other.required),
                credentialChange: credentialChange.union(other.credentialChange)
            )
        }

        static func from(_ observation: WalletRepository.VaultObservation?,
                         excluding unreadable: Set<String> = [], originalEnvelopeDigest: Data? = nil) -> Self {
            let change = observation?.change ?? .wallets([])
            let credentialChange = CredentialChange(change, originalEnvelopeDigest: originalEnvelopeDigest)
            if change.foundCorruption {
                return Self(repository: observation?.repository, required: .corrupt, credentialChange: credentialChange)
            }
            return Self(repository: observation?.repository, reported: change, required: .wallets(unreadable),
                        credentialChange: credentialChange)
        }

        func unresolvedWalletIDs(in source: SafariApprovalSourceSnapshot, verifiedBy status: WalletStoreValidity.Snapshot) -> Set<String>? {
            var unresolved: Set<String>
            if required.foundCorruption {
                guard let corruptRevision = status.lastCorruptionRevision,
                      status.lastSuccessfulLoadRevision > corruptRevision else { return nil }
                unresolved = Set(source.wallets.map(\.walletID))
            } else {
                guard !required.credentialChanged else { return nil }
                unresolved = required.walletIDs
            }
            guard !unresolved.isEmpty else { return [] }
            guard let credential = try? source.password.sha256Digest() else { return nil }
            for record in source.wallets where unresolved.contains(record.walletID) {
                guard let check = status.checks[record.walletID], check.result == .verified,
                      check.material.credentialDigest == credential,
                      check.sourceDigest == Data(SHA256.hash(data: record.storedKeyJSON)) else { continue }
                unresolved.remove(record.walletID)
            }
            return unresolved
        }
    }

    private var pendingRetirement: PendingRetirement?
    private let waitToReconcile: @Sendable () async -> Void

    init(
        vault: SafariApprovalVault,
        defaults: any SharedPreferenceStorage = UserDefaultsPreferenceStorage.standard,
        integrityKeyStore: SafariApprovalIntegrityKeyStoring = SafariApprovalIntegrityKeychainStore(),
        synchronizeDefaults: @escaping SynchronizeDefaults = { $0.synchronize() },
        notificationCenter: NotificationCenter = .default,
        waitToReconcile: @escaping @Sendable () async -> Void = {},
        waitForReconciliationRetry: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(100))
        },
        sourceSnapshot: @escaping @Sendable () async throws -> SafariApprovalSourceSnapshot?
    ) {
        self.vault = vault
        metadata = PublicationStorage(defaults: defaults, synchronize: synchronizeDefaults)
        self.integrityKeyStore = integrityKeyStore
        self.notificationCenter = notificationCenter
        self.waitToReconcile = waitToReconcile
        self.waitForReconciliationRetry = waitForReconciliationRetry
        self.sourceSnapshot = sourceSnapshot
    }

    deinit { reconciliationRetry?.task.cancel() }

    func start(backgroundTask: @escaping BackgroundTask, protectedDataDidBecomeAvailable: Notification.Name) async {
        guard self.backgroundTask == nil else { return }
        self.backgroundTask = backgroundTask
        let observer = VaultProtectedDataObservation(
            center: notificationCenter,
            name: protectedDataDidBecomeAvailable
        ) { [weak self] in
            Task { await self?.reconcile() }
        }
        protectedDataObservation.withLock { $0 = observer }
        reconcile()
    }

    func reconcile() {
        retirementRetryAvailable = true
        enqueue(.publish)
    }

    nonisolated func publicationDigestForObservation() -> Data? { publicationMetadata()?.envelopeDigest }

    func sourceDidChange(_ change: WalletSourceChange, from repository: WalletRepository,
                         originalEnvelopeDigest: Data? = nil) {
        guard !change.isEmpty else { return }
        retryOnReload.withLock { $0 = true }
        let credentialChange = CredentialChange(change, originalEnvelopeDigest: originalEnvelopeDigest)
        queueRetirement(.init(repository: repository, reported: change, credentialChange: credentialChange))
    }

    func retire(_ change: WalletSourceChange, from repository: WalletRepository? = nil) {
        guard !change.isEmpty else { return }
        queueRetirement(.init(repository: repository, required: change, credentialChange: .init(change)))
    }

    private func rememberRetirement(_ request: PendingRetirement) {
        if let pending = pendingRetirement {
            pendingRetirement = pending.union(request)
        } else {
            retirementRetryAvailable = true
            pendingRetirement = request
        }
    }

    private func queueRetirement(_ request: PendingRetirement, using lease: SafariApprovalVault.CoordinationLease? = nil) {
        rememberRetirement(request)
        _ = retirePendingWallets(using: lease, for: .retire)
    }

    private func verifiedPublication(for request: inout PendingRetirement) -> SafariApprovalVault.Retirement.VerifiedPublication? {
        guard let repository = request.repository else { return nil }
        let status = repository.validity.snapshot
        if request.required.foundCorruption, status.hasUnresolvedCorruption { return nil }
        if request.reported.isEmpty, !request.required.affectsAllWallets,
           !request.required.walletIDs.contains(where: { status.checks[$0]?.result == .verified }) { return nil }
        guard let published = publicationMetadata() else { return nil }
        let comparison = repository.publicationSourceForComparison()
        request.reported = request.reported.union(comparison.change)
        if comparison.change.credentialChanged {
            request.credentialChange = request.credentialChange.union(.observed(at: published.envelopeDigest))
        }
        guard var source = comparison.source else { return nil }
        defer { source.resetSecrets() }
        if case .observed(let original) = request.credentialChange {
            guard let original, original != published.envelopeDigest else { return nil }
        }
        guard source.catalog.isValid, let catalog = try? source.catalog.canonicalData(),
              let key = try? integrityKeyStore.loadOrCreate() else { return nil }
        defer { key.invalidate() }
        guard key.count == 32,
              (try? SafariApprovalVault.sourceAuthenticationCode(source: source, catalogData: catalog, integrityKey: key)) == published.sourceMAC,
              let unresolved = request.unresolvedWalletIDs(in: source, verifiedBy: status)
        else { return nil }
        return .init(envelopeDigest: published.envelopeDigest, unresolvedWalletIDs: unresolved)
    }

    private func retirePendingWallets(using heldLease: SafariApprovalVault.CoordinationLease? = nil, for work: Work) -> Bool {
        guard var request = pendingRetirement else { return true }
        do {
            guard let lease = try heldLease ?? vault.tryAcquireCoordinationLease() else {
                retryOnReload.withLock { $0 = true }
                scheduleRetry(work)
                return false
            }
            defer { if heldLease == nil { lease.release() } }
            let verified = verifiedPublication(for: &request)
            pendingRetirement = request
            let reason = SafariApprovalVault.Retirement.affected(request.affected, verified: verified)
            if try vault.retire(reason, coordinationLease: lease) {
                retryOnReload.withLock { $0 = true }
            }
            pendingRetirement = nil
            if reconciliationRetry?.work == .retire { cancelReconciliationRetry() }
            return true
        } catch {
            SafariApprovalDiagnostics.record("retire stale approval keys", error: error)
            retryOnReload.withLock { $0 = true }
            if retirementRetryAvailable {
                retirementRetryAvailable = false
                scheduleRetry(work)
            }
            return false
        }
    }

    private func enqueue(_ work: Work) {
        requestedWork = max(work, requestedWork ?? .retire)
        guard reconciliationTask == nil else { return }
        reconciliationTask = Task { [weak self] in
            guard let self else { return }
            await self.runReconciliation()
        }
    }

    func waitForReconciliation() async {
        while let reconciliationTask { await reconciliationTask.value }
    }

    private func runReconciliation() async {
        defer { reconciliationTask = nil }
        while requestedWork != nil {
            await waitToReconcile()
            guard let work = requestedWork else { return }
            requestedWork = nil
            guard retirePendingWallets(for: work), work != .retire else { continue }
            await reconcileIfAvailable(work)
        }
    }

    @concurrent
    private nonisolated func loadSourceSnapshot() async throws -> SafariApprovalSourceSnapshot? {
        try await sourceSnapshot()
    }

    private func reconcileIfAvailable(_ work: Work) async {
        guard let begin = backgroundTask,
              let activity = SafariApprovalReconciliationActivity(begin: begin) else { return }
        defer { activity.finish() }
        let result: ReconciliationResult
        do {
            guard let coordinationLease = try activity.acquireLease(from: vault) else {
                try activity.withActive { scheduleRetry(work) }
                return
            }
            cancelReconciliationRetry()
            isPublishing = true
            defer { isPublishing = false }
            result = await reconcilePublishedSource(coordinationLease: coordinationLease, activity: activity)
        } catch is CancellationError {
            return
        } catch {
            cancelReconciliationRetry()
            SafariApprovalDiagnostics.record("acquire coordination lock", error: error)
            result = .failure(error)
        }

        switch result {
        case .complete:
            if pendingRetirement == nil { retryOnReload.withLock { $0 = false } }
        case .deferred:
            break
        case .retryableFailure:
            retryOnReload.withLock { $0 = true }
            if work == .publish { try? activity.withActive { scheduleRetry(.retryPublication) } }
        case .retirementPending:
            retryOnReload.withLock { $0 = true }
            if work == .publish { scheduleRetry(.retryPublication) }
            else { enqueue(.retire) }
        }
    }

    private func scheduleRetry(_ work: Work) {
        if !isPublishing, let requestedWork, requestedWork >= work { return }
        if let scheduled = reconciliationRetry {
            reconciliationRetry?.work = max(work, scheduled.work)
            return
        }
        let waitForReconciliationRetry = waitForReconciliationRetry
        let task = Task<Void, Never> { [weak self] in
            let elapsed = (try? await waitForReconciliationRetry()) != nil
            await self?.finishRetryDelay(elapsed: elapsed)
        }
        reconciliationRetry = (work, task)
    }

    private func finishRetryDelay(elapsed: Bool) {
        guard !Task.isCancelled, let scheduled = reconciliationRetry else { return }
        reconciliationRetry = nil
        guard elapsed else { return }
        if isPublishing {
            guard retirePendingWallets(for: scheduled.work), scheduled.work != .retire else { return }
        }
        enqueue(scheduled.work)
    }

    private func cancelReconciliationRetry() {
        reconciliationRetry?.task.cancel()
        reconciliationRetry = nil
    }

    func performSourceMutation<Preparation: Sendable, Result: Sendable>(
        preparing prepare: @escaping @Sendable () async throws -> Preparation,
        _ operation: @escaping @Sendable (Preparation) async throws -> Result
    ) async throws -> Result {
        try await performSourceMutation { willMutateSource in
            let prepared = try await prepare()
            try Task.checkCancellation()
            try willMutateSource()
            try Task.checkCancellation()
            return try await operation(prepared)
        }
    }

    func performSourceMutation<Result: Sendable>(
        checking repository: WalletRepository? = nil,
        _ operation: @Sendable (_ willMutateSource: @escaping @Sendable () throws -> Void) async throws -> Result
    ) async throws -> Result {
        var remainingExecutionWait = Duration.nanoseconds(Int64(SafariApprovalVault.coordinationLockTimeoutNanoseconds))
        var waitStarted: ContinuousClock.Instant?
        let lease: SafariApprovalVault.CoordinationLease
        while true {
            try Task.checkCancellation()
            if let waitStarted { remainingExecutionWait -= waitStarted.duration(to: .now) }
            waitStarted = nil
            if !isPublishing {
                do {
                    if let acquired = try vault.tryAcquireCoordinationLease() {
                        lease = acquired
                        break
                    }
                } catch {
                    throw SafariApprovalVault.Error.unavailable
                }
                guard remainingExecutionWait > .zero else { throw SafariApprovalVault.Error.unavailable }
                waitStarted = .now
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let previousCorruption = repository?.validity.snapshot.lastCorruptionRevision
        let mutation = Mutex((active: true, attempted: false, invalidated: false))
        defer {
            let attempted = mutation.withLock { mutation in
                mutation.active = false
                return mutation.attempted
            }
            let current = repository?.validity.snapshot
            let detectedCorruption = current?.lastCorruptionRevision != previousCorruption
            if detectedCorruption || current?.hasUnresolvedCorruption == true {
                queueRetirement(.init(repository: repository, required: .corrupt), using: lease)
            }
            lease.release()
            if attempted || (detectedCorruption && current?.isValid == true) {
                cancelReconciliationRetry()
                reconcile()
            }
        }
        let vault = vault
        let metadata = metadata
        return try await operation {
            try mutation.withLock { mutation in
                guard mutation.active else { throw SafariApprovalVault.Error.unavailable }
                guard !mutation.invalidated else { return }
                mutation.attempted = true
                do { try vault.clear(coordinationLease: lease) }
                catch { throw SafariApprovalVault.Error.unavailable }
                metadata.remove()
                if !metadata.synchronize() {
                    SafariApprovalDiagnostics.record("invalidate publication metadata", error: SafariApprovalVault.Error.unavailable)
                }
                mutation.invalidated = true
            }
        }
    }

    private func reconcilePublishedSource(
        coordinationLease: SafariApprovalVault.CoordinationLease,
        activity: SafariApprovalReconciliationActivity
    ) async -> ReconciliationResult {
        let originalEnvelopeDigest = publicationMetadata()?.envelopeDigest
        func deferPublication(_ retirement: PendingRetirement) -> ReconciliationResult {
            guard !retirement.affected.isEmpty else { return .deferred }
            do {
                _ = try activity.withActive {
                    try vault.retire(.affected(retirement.affected), coordinationLease: coordinationLease)
                }
                retryOnReload.withLock { $0 = true }
            } catch {
                if !(error is CancellationError) {
                    SafariApprovalDiagnostics.record("retire interrupted publication", error: error)
                }
                rememberRetirement(retirement)
                return .retirementPending
            }
            return .deferred
        }

        func clearAfterFailure(_ operation: String, _ error: any Error,
                               retirement: PendingRetirement? = nil) -> ReconciliationResult {
            SafariApprovalDiagnostics.record(operation, error: error)
            let cleanup = clearVaultLocked(coordinationLease: coordinationLease, activity: activity)
            if cleanup != .complete, let retirement, !retirement.affected.isEmpty {
                rememberRetirement(retirement)
                if cleanup == .retryableFailure, retirement.affected.credentialChanged, !retirement.affected.foundCorruption {
                    retirementRetryAvailable = false
                    scheduleRetry(.retire)
                    return .failure(error)
                }
                return .retirementPending
            }
            return ReconciliationResult.failure(error) == .retryableFailure ? .retryableFailure : cleanup
        }

        var source: SafariApprovalSourceSnapshot
        do {
            try activity.checkCancellation()
            guard let loaded = try await loadSourceSnapshot() else {
                return clearVaultLocked(coordinationLease: coordinationLease, activity: activity)
            }
            source = loaded
        } catch let interrupted as WalletRepository.InterruptedVaultRead {
            let request = PendingRetirement.from(interrupted.observation, originalEnvelopeDigest: originalEnvelopeDigest)
            switch interrupted.reason {
            case is CancellationError, WalletCredentialError.failedToRead(errSecInteractionNotAllowed):
                return deferPublication(request)
            default:
                return clearAfterFailure("load source snapshot", interrupted.reason, retirement: request)
            }
        } catch is CancellationError {
            return .deferred
        } catch WalletCredentialError.failedToRead(let status)
            where status == errSecInteractionNotAllowed {
            return .deferred
        } catch {
            return clearAfterFailure("load source snapshot", error)
        }
        defer { source.resetSecrets() }

        let retirement = PendingRetirement.from(source.observation, excluding: source.unavailableWalletIDs,
                                                originalEnvelopeDigest: originalEnvelopeDigest)
        let integrityKey: SecretBytes
        do {
            if !source.unavailableWalletIDs.isEmpty {
                let retired = try activity.withActive {
                    try vault.retire(.affected(.wallets(source.unavailableWalletIDs)), coordinationLease: coordinationLease)
                }
                if retired { retryOnReload.withLock { $0 = true } }
            }
            integrityKey = try activity.withActive { try integrityKeyStore.loadOrCreate() }
        } catch is CancellationError {
            return deferPublication(retirement)
        } catch SafariApprovalVault.Error.keychainFailure(let status)
            where status == errSecInteractionNotAllowed {
            return deferPublication(retirement)
        } catch {
            return clearAfterFailure("load integrity key", error, retirement: retirement)
        }
        defer { integrityKey.invalidate() }
        guard integrityKey.count == 32 else {
            return clearAfterFailure("validate integrity key", SafariApprovalVault.Error.invalidKey, retirement: retirement)
        }

        do {
            let prepared = try SafariApprovalVault.AuthenticatedSource(source, integrityKey: integrityKey)
            let existing = publicationMetadata().flatMap { $0.sourceMAC == prepared.sourceMAC ? $0 : nil }
            if let existing {
                switch vault.publicationStatus(prepared, expectedGeneration: existing.generation,
                                               expectedEnvelopeDigest: existing.envelopeDigest) {
                case .current:
                    persistPublicationMetadata(existing, activity: activity)
                    return .complete
                case .unavailable(let status):
                    let error = SafariApprovalVault.Error.keychainFailure(status)
                    SafariApprovalDiagnostics.record("verify publication key", error: error)
                    return .failure(error)
                case .stale: break
                }
            }
            try activity.withActive {
                _ = try vault.retire(.stale(verifiedDigest: existing?.envelopeDigest), coordinationLease: coordinationLease)
            }
            let publication = try vault.publish(coordinationLease: coordinationLease, activity: activity) { prepared }
            persistPublicationMetadata(PublicationMetadata(
                generation: publication.generation,
                envelopeDigest: publication.envelopeDigest,
                sourceMAC: publication.sourceMAC
            ), activity: activity)
            return .complete
        } catch is CancellationError {
            return deferPublication(retirement)
        } catch {
            return clearAfterFailure("publish approval vault", error, retirement: retirement)
        }
    }

    nonisolated private func publicationMetadata() -> PublicationMetadata? {
        guard let data = metadata.data(),
              let metadata = try? JSONDecoder().decode(
                  PublicationMetadata.self,
                  from: data
              ) else { return nil }
        return metadata
    }

    private func persistPublicationMetadata(
        _ metadata: PublicationMetadata,
        activity: SafariApprovalReconciliationActivity? = nil
    ) {
        if let activity {
            _ = try? activity.withActive { persistPublicationMetadata(metadata) }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(metadata)
        } catch {
            SafariApprovalDiagnostics.record("encode publication metadata", error: error)
            return
        }
        self.metadata.set(data)
        if !self.metadata.synchronize() {
            SafariApprovalDiagnostics.record(
                "persist publication metadata",
                error: SafariApprovalVault.Error.unavailable
            )
        }
    }

    private func clearVaultLocked(
        coordinationLease: SafariApprovalVault.CoordinationLease,
        activity: SafariApprovalReconciliationActivity
    ) -> ReconciliationResult {
        (try? activity.withActive {
            defer {
                metadata.remove()
                _ = metadata.synchronize()
            }
            do {
                try vault.clear(coordinationLease: coordinationLease)
                return ReconciliationResult.complete
            } catch {
                try? vault.deleteAllKeys(coordinationLease: coordinationLease)
                return .failure(error)
            }
        }) ?? .deferred
    }

    private static let publicationMetadataKey =
        "SafariApprovalVault.hostPublicationMetadata.v1"
}
#endif

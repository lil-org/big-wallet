import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation
import CryptoKit
import Security
import Synchronization

struct WalletStoreSync {

#if os(macOS)
    private static let senderProcessId = String(ProcessInfo.processInfo.processIdentifier)
#endif

    static func postLocalChange(_ name: Notification.Name = .walletsChanged) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            Task { @MainActor in
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }

    static func postLocalAndExternalChange(_ name: Notification.Name = .walletStoreChanged) {
        postLocalChange(name == .walletNamesChanged ? .walletDisplayNamesChanged : .walletsChanged)
        postExternalChange(name)
    }

#if os(macOS)
    static func startObserving(_ observer: Any, selector: Selector) {
        for name in [Notification.Name.walletStoreChanged, .walletNamesChanged] {
            DistributedNotificationCenter.default().addObserver(observer, selector: selector, name: name,
                                                                 object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    static func stopObserving(_ observer: Any) {
        DistributedNotificationCenter.default().removeObserver(observer)
    }

    static func isExternalChange(_ notification: Notification) -> Bool {
        guard let sender = notification.object as? String else { return true }
        return sender != senderProcessId
    }

    static func postExternalChange(_ name: Notification.Name) {
        DistributedNotificationCenter.default().post(name: name, object: senderProcessId)
    }
#else
    static func startObserving(_: Any, selector _: Selector) {}
    static func stopObserving(_: Any) {}
    static func isExternalChange(_: Notification) -> Bool { false }
    static func postExternalChange(_: Notification.Name) {}
#endif

}

struct WalletStoreChangeNotifications: Sendable {
    let postLocalChange: @MainActor @Sendable () -> Void
    let postMutation: @MainActor @Sendable () -> Void
    let startObserving: @MainActor @Sendable (Any, Selector) -> Void
    let stopObserving: @MainActor @Sendable (Any) -> Void
    let isExternalChange: @Sendable (Notification) -> Bool

    static let live = WalletStoreChangeNotifications(
        postLocalChange: { WalletStoreSync.postLocalChange() },
        postMutation: { WalletStoreSync.postLocalAndExternalChange() },
        startObserving: { WalletStoreSync.startObserving($0, selector: $1) },
        stopObserving: { WalletStoreSync.stopObserving($0) },
        isExternalChange: { WalletStoreSync.isExternalChange($0) }
    )
}

private struct UnavailableWalletSourceMutator: WalletSourceMutating {
    func perform<Payload, Result>(
        preparing: () throws -> PreparedWalletSourceMutation<Payload>,
        beforeCommit: () throws -> Void,
        commit: (Payload) throws -> Result
    ) throws -> Result {
        throw WalletsManager.Error.keychainAccessFailure
    }
}

final class WalletStoreValidity: Sendable {
    struct RecoveryWallet: Equatable, Sendable {
        let wallet: WalletSnapshot
        let sourceDigest: Data
    }

    struct WalletCheck: Equatable, Sendable {
        let wallet: WalletSnapshot
        let sourceDigest: Data
        let material: WalletRepository.MaterialIdentity
        let result: WalletSnapshotValidation.Verification
    }

    enum LoadOutcome: Equatable, Sendable {
        case valid
        case unavailable
        case corrupt(recoveryWallets: [RecoveryWallet])
    }

    enum Status: Equatable, Sendable {
        case uninitialized
        case loaded(LoadOutcome)
    }

    struct Snapshot: Sendable {
        var checks = [String: WalletCheck]()
        var lastSuccessfulLoadRevision: UInt64 = 0
        var lastMutationRevision: UInt64 = 0
        fileprivate var pendingMutation: WalletRepository.State?
        var inventoryRevision: UInt64 { max(lastSuccessfulLoadRevision, lastMutationRevision) }
        var lastFailureRevision: UInt64 = 0
        var revision: UInt64 { max(inventoryRevision, lastFailureRevision) }
        var lastCorruptionRevision: UInt64?
        var epoch: UInt64 = 0
        var externalChangeRevision: UInt64 = 0
        var status = Status.uninitialized

        var isValid: Bool { status == .loaded(.valid) }
        var unavailableWalletIDs: Set<String> {
            Set(checks.compactMap { $0.value.result == .verified ? nil : $0.key })
        }
        var recoveryWallets: [RecoveryWallet] {
            guard case .loaded(.corrupt(let wallets)) = status else { return [] }
            return wallets
        }
    }

    struct Token: Sendable {
        fileprivate enum Mode: Sendable {
            case validStore
            case recovery(sourceDigest: Data)
        }

        fileprivate let epoch: UInt64
        let store: WalletStoreValidity
        fileprivate let mode: Mode

        var isCurrent: Bool { store.accepts(self) }

        fileprivate var isRecovery: Bool {
            if case .recovery = mode { return true }
            return false
        }

        func acceptsExport(_ binding: WalletSecretExportBinding) -> Bool {
            binding.storeEpoch == epoch && isCurrent
        }
    }

    private let state = Mutex(Snapshot())
    var snapshot: Snapshot { state.withLock { $0 } }

    func recordLoad(_ outcome: LoadOutcome, revision: UInt64, observedExternalChange: UInt64) {
        state.withLock {
            guard revision >= $0.revision else { return }
            let current: LoadOutcome
            if case .corrupt = outcome, observedExternalChange != $0.externalChangeRevision {
                current = .corrupt(recoveryWallets: [])
            } else {
                current = outcome
            }
            let status = Status.loaded(current)
            if $0.status != status { $0.epoch &+= 1 }
            switch current {
            case .valid:
                $0.lastSuccessfulLoadRevision = revision
            case .unavailable, .corrupt:
                $0.lastFailureRevision = revision
                if case .corrupt = current { $0.lastCorruptionRevision = revision }
            }
            $0.status = status
        }
    }

    func noteExternalChange() {
        state.withLock {
            $0.externalChangeRevision &+= 1
            if !$0.recoveryWallets.isEmpty {
                $0.status = .loaded(.corrupt(recoveryWallets: []))
                $0.epoch &+= 1
            }
        }
    }

    @discardableResult
    func updateChecks(_ checks: [String: WalletCheck]) -> Bool {
        state.withLock {
            guard $0.checks != checks else { return false }
            $0.checks = checks
            return true
        }
    }

    func recordMutation(_ mutation: WalletRepository.State) {
        state.withLock {
            guard mutation.revision > $0.lastMutationRevision else { return }
            $0.checks = [:]
            $0.lastMutationRevision = mutation.revision
            $0.pendingMutation = mutation
        }
    }

    func takePendingMutation() -> WalletRepository.State? {
        state.withLock { state in
            defer { state.pendingMutation = nil }
            return state.pendingMutation
        }
    }

    func token() throws -> Token {
        try state.withLock { state in
            guard state.isValid else { throw WalletsManager.Error.keychainAccessFailure }
            return Token(epoch: state.epoch, store: self, mode: .validStore)
        }
    }

    func token(forExporting wallet: WalletSnapshot) throws -> Token {
        try state.withLock { state in
            guard wallet.encryptedMaterialDigest != nil else { throw WalletsManager.Error.keychainAccessFailure }
            if state.isValid {
                return Token(epoch: state.epoch, store: self, mode: .validStore)
            }
            guard let source = state.recoveryWallets.first(where: { $0.wallet.matchesDisplayedWallet(wallet) }) else {
                throw WalletsManager.Error.keychainAccessFailure
            }
            return Token(epoch: state.epoch, store: self, mode: .recovery(sourceDigest: source.sourceDigest))
        }
    }

    private func accepts(_ token: Token) -> Bool {
        token.store === self && state.withLock { state in
            guard state.epoch == token.epoch else { return false }
            switch (token.mode, state.status) {
            case (.validStore, .loaded(.valid)), (.recovery, .loaded(.corrupt)): return true
            default: return false
            }
        }
    }

    func validate(_ token: Token) throws {
        guard accepts(token) else {
            throw WalletsManager.Error.keychainAccessFailure
        }
    }
}

@MainActor
public final class WalletsManager: NSObject {
    public enum LoadFailure: Swift.Error, Equatable, Sendable {
        case unavailable, corrupt
    }

    public enum LoadState: Equatable, Sendable {
        case idle, loading, ready, failed(LoadFailure)
    }

    public enum Error: Swift.Error {
        case keychainAccessFailure
        case invalidInput
        case lastAccountChanged
        case accountSourceChanged
        case failedToDeriveAccount
        case unreadableBackup
    }

    public enum InputValidationResult: Sendable {
        case valid, invalid, requiresPassword, inputTooLarge

        public var canSubmit: Bool { self == .valid || self == .requiresPassword }
    }

    struct PrivateKeyImport: Sendable {
        let privateKey: WalletPrivateKey
        let coin: WalletCoin
    }

    nonisolated let repository: WalletRepository
#if os(iOS) || os(visionOS)
    var approvalVaultHost: SafariApprovalVaultHost!
#endif
    private let metadata: WalletsMetadataService?
    private let publishLocalChange: @MainActor () -> Void
    private nonisolated let notifications: WalletStoreChangeNotifications
    private struct LoadPresentation: Equatable {
        let state: LoadState
        let recoveryEpoch: UInt64?
    }

    private struct PublishedSnapshot {
        let store: WalletRepository.State?
        let load: LoadPresentation
    }

    private var published = PublishedSnapshot(store: nil, load: .init(state: .idle, recoveryEpoch: nil))
    public var wallets: [WalletSnapshot] { published.store?.wallets ?? [] }
    public var loadState: LoadState { published.load.state }
    public var hasLoadedSnapshot: Bool { published.store != nil }
    public var isStoreReady: Bool { walletPresentation.isStoreReady }
    public var offersWalletRecovery: Bool { walletPresentation.offersRecovery }
    public var walletsForDisplay: [WalletSnapshot] { walletPresentation.wallets }
    public var canExportWallets: Bool { walletPresentation.isAvailable }

    private func verification(of wallet: WalletSnapshot) -> WalletSnapshotValidation.Verification? {
#if os(iOS) || os(visionOS)
        let current = validity.snapshot
        guard let check = current.checks[wallet.id], check.wallet.matchesDisplayedWallet(wallet) else { return nil }
        if case .loaded(.corrupt) = current.status,
           !current.recoveryWallets.contains(where: { $0.wallet.id == wallet.id && $0.sourceDigest == check.sourceDigest }) {
            return nil
        }
        return check.result
#else
        .verified
#endif
    }

    public func isWalletUnreadable(_ wallet: WalletSnapshot) -> Bool {
        switch verification(of: wallet) {
        case .unreadable, .ownershipMismatch: true
        default: false
        }
    }

    public func needsWalletCheck(_ wallet: WalletSnapshot) -> Bool {
        guard !wallet.accounts.isEmpty else { return false }
        let check = verification(of: wallet)
        return check == nil || check == .overBudget
    }

    public func canEdit(_ wallet: WalletSnapshot) -> Bool {
        let presentation = walletPresentation
        return presentation.isStoreReady && wallet.encryptedMaterialDigest != nil &&
            presentation.wallets.contains { $0.hasSameAccountSource(as: wallet) && $0.accounts == wallet.accounts } &&
            (wallet.accounts.isEmpty || verification(of: wallet) == .verified)
    }

    public func canRename(_ wallet: WalletSnapshot, account: WalletAccount? = nil) -> Bool {
        let presentation = walletPresentation
        guard presentation.isAvailable,
              let current = presentation.wallets.first(where: { $0.id == wallet.id && $0.isMnemonic == wallet.isMnemonic }) else { return false }
        return account.map { current.hasAccountMatching($0) } ?? true
    }

    public func canExport(_ wallet: WalletSnapshot) -> Bool {
        let presentation = walletPresentation
        guard presentation.isAvailable, presentation.contains(wallet) else { return false }
        if presentation.offersRecovery { return !wallet.accounts.isEmpty || wallet.isMnemonic }
        return !wallet.accounts.isEmpty && !isWalletUnreadable(wallet) &&
            validity.snapshot.checks[wallet.id]?.wallet.matchesDisplayedWallet(wallet) != false
    }

    public func canUsePublicAccount(_ account: WalletAccount, wallet: WalletSnapshot) -> Bool {
        guard verification(of: wallet) == .verified else { return false }
        let presentation = walletPresentation
        return presentation.permitsPublicActions && presentation.wallets.contains {
            $0.hasSameAccountSource(as: wallet) && $0.hasAccountMatching(account)
        }
    }

    private struct WalletPresentation {
        let wallets: [WalletSnapshot]
        let isStoreReady: Bool
        let offersRecovery: Bool
        let permitsPublicActions: Bool
        var isAvailable: Bool { isStoreReady || offersRecovery }

        func contains(_ wallet: WalletSnapshot) -> Bool {
            wallets.contains { $0.matchesDisplayedWallet(wallet) }
        }
    }

    private var walletPresentation: WalletPresentation {
        let current = validity.snapshot
        let recovery = current.recoveryWallets.map(\.wallet)
        let displayedWallets: [WalletSnapshot]
        if case .loaded(.corrupt) = current.status {
            displayedWallets = recovery
        } else if let corruptionRevision = current.lastCorruptionRevision,
                  (published.store?.revision ?? 0) <= corruptionRevision {
            displayedWallets = []
        } else {
            displayedWallets = wallets
        }
        let allowsPublicActions = published.store.map {
            $0.revision >= current.lastMutationRevision && $0.externalChangeRevision == current.externalChangeRevision
        } ?? false
        return WalletPresentation(wallets: displayedWallets,
                                  isStoreReady: loadState == .ready && current.isValid,
                                  offersRecovery: loadState == .failed(.corrupt) && !recovery.isEmpty,
                                  permitsPublicActions: !recovery.isEmpty || allowsPublicActions)
    }

    private var validity: WalletStoreValidity { repository.validity }
    private var hasCurrentPublishedSnapshot: Bool {
        guard let store = published.store else { return false }
        let current = validity.snapshot
        return loadState == .ready && current.isValid && store.revision == current.revision &&
            store.externalChangeRevision == current.externalChangeRevision
    }
    @MainActor
    private final class ReloadResult {
        let ready: Bool
        init(ready: Bool) { self.ready = ready }

#if os(iOS) || os(visionOS)
        private var vaultRequest: Task<Void, Never>?

        func reconcileVault(_ host: SafariApprovalVaultHost) async {
            if let vaultRequest { return await vaultRequest.value }
            let request = Task { await host.reconcile() }
            vaultRequest = request
            await request.value
        }
#endif
    }

    private var reloadTask: Task<ReloadResult, Never>?
    private var isObservingExternalChanges = false
    private var externalReload: Task<Void, Never>?
    let authorityID: UUID
    private let clock: @Sendable () -> ContinuousClock.Instant
    private struct InitialBackupAuthorization {
        let encryptedMaterialDigest: Data
        let binding: WalletSecretExportBinding
        let challenge: WalletAuthenticationChallenge
        let access: WalletAccessSession
    }
    private var initialBackupBindings = [String: InitialBackupAuthorization]()

    init(
        keychain: Keychain,
        publishLocalChange: (@MainActor () -> Void)? = nil,
        walletSourceMutator: (any WalletSourceMutating)? = nil,
        keyDerivation: WalletRepository.SigningKeyDerivation = .live,
        notifications: WalletStoreChangeNotifications = .live,
        metadata: WalletsMetadataService? = nil,
        authorityID: UUID = UUID(),
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        repository = WalletRepository(
            keychain: keychain, walletSourceMutator: walletSourceMutator,
            keyDerivation: keyDerivation
        )
        self.metadata = metadata
        self.publishLocalChange = publishLocalChange ?? notifications.postLocalChange
        self.notifications = notifications
        self.authorityID = authorityID
        self.clock = clock
        super.init()
    }

    isolated deinit {
        externalReload?.cancel()
        reloadTask?.cancel()
        notifications.stopObserving(self)
    }

    @discardableResult
    public func start() async -> Bool {
        startObservingExternalChanges()
        return await reloadFromStore()
    }

    @discardableResult
    public func reloadFromStore() async -> Bool {
        guard !Task.isCancelled else { return false }
        let result = await sharedReload()
        return !Task.isCancelled && result.ready && hasCurrentPublishedSnapshot
    }

#if os(iOS) || os(visionOS)
    public func retryWalletLoad() async {
        await reloadForForeground()
        await approvalVaultHost?.waitForReconciliation()
    }

    public func reloadForForeground() async {
        guard !Task.isCancelled else { return }
        let result = await sharedReload()
        guard !Task.isCancelled, let approvalVaultHost else { return }
        await result.reconcileVault(approvalVaultHost)
    }
#endif

    private func sharedReload() async -> ReloadResult {
        if let reloadTask { return await reloadTask.value }
        let task = Task { [weak self] in
            guard let self else { return ReloadResult(ready: false) }
            return await performReload()
        }
        reloadTask = task
        reconcileLoadPresentation()
        return await task.value
    }

    private func performReload() async -> ReloadResult {
        while true {
            let observed = validity.snapshot.externalChangeRevision
            let result = await repository.load()
            let current = validity.snapshot
            if !Task.isCancelled, observed != current.externalChangeRevision {
                if case .failed = result { reconcileLoadPresentation(showLoading: false) }
                continue
            }
            reloadTask = nil
#if os(iOS) || os(visionOS)
            let needsVaultReconciliation = current.lastFailureRevision > (published.store?.revision ?? 0)
#endif
            let shouldPublish: Bool
            switch result {
            case .loaded(let state):
                shouldPublish = state.revision >= validity.snapshot.inventoryRevision && apply(state)
            case .failed:
                shouldPublish = false
            case .cancelled:
                reconcileLoadPresentation()
                return ReloadResult(ready: false)
            }
            reconcileLoadPresentation()
            metadata?.refresh()
            if shouldPublish { publishLocalChange() }
            let outcome = ReloadResult(ready: isStoreReady)
#if os(iOS) || os(visionOS)
            if case .loaded(.corrupt) = current.status {
                await approvalVaultHost?.retire(.corrupt)
            } else if shouldPublish, hasCurrentPublishedSnapshot, !current.checks.isEmpty || wallets.allSatisfy({ $0.accounts.isEmpty }) {
                await approvalVaultHost?.retire(.unreadable(current.unavailableWalletIDs))
            }
            if shouldPublish, hasCurrentPublishedSnapshot, let approvalVaultHost,
               needsVaultReconciliation || approvalVaultHost.needsRecovery {
                await outcome.reconcileVault(approvalVaultHost)
            }
#endif
            return outcome
        }
    }

    private func reconcileLoadPresentation(showLoading: Bool = true) {
        let current = validity.snapshot
        let state: LoadState
        if current.isValid, hasLoadedSnapshot {
            state = .ready
        } else if !current.recoveryWallets.isEmpty {
            state = .failed(.corrupt)
        } else if showLoading, reloadTask != nil {
            state = .loading
        } else {
            switch current.status {
            case .uninitialized, .loaded(.valid): state = .idle
            case .loaded(.unavailable): state = .failed(.unavailable)
            case .loaded(.corrupt): state = .failed(.corrupt)
            }
        }
        let load = LoadPresentation(state: state, recoveryEpoch: state == .failed(.corrupt) ? current.epoch : nil)
        guard load != published.load else { return }
        published = PublishedSnapshot(store: published.store, load: load)
        NotificationCenter.default.post(name: .walletsLoadStateChanged, object: self)
    }

    private func requireValidStore() async throws -> WalletStoreValidity.Token {
        try Task.checkCancellation()
        if loadState == .idle { _ = await reloadFromStore() }
        try Task.checkCancellation()
        return try validity.token()
    }

    private func exportToken(for wallet: WalletSnapshot) async throws -> WalletStoreValidity.Token {
        if loadState == .idle { _ = await reloadFromStore() }
        try Task.checkCancellation()
        let presentation = walletPresentation
        guard presentation.isAvailable, presentation.wallets.contains(where: { $0.hasSameAccountSource(as: wallet) }) else {
            throw Error.keychainAccessFailure
        }
        return try validity.token(forExporting: wallet)
    }

    public func reviewCatalog() -> WalletReviewCatalog? {
        guard hasCurrentPublishedSnapshot else { return nil }
        let catalog = WalletAccountCatalog(snapshots: wallets)
        guard catalog.isValid, let data = try? catalog.canonicalData() else { return nil }
        return WalletReviewCatalog(
            identity: WalletCatalogIdentity(generation: nil, catalogData: data),
            orderedAccounts: wallets.flatMap { wallet in
                wallet.accounts.map { SpecificWalletAccount(walletId: wallet.id, account: $0) }
            }
        )
    }

    public func currentWallet(id: String) -> WalletSnapshot? {
        wallets.first { $0.id == id }
    }

#if os(iOS) || os(visionOS)
    nonisolated func makeSafariApprovalSourceReader() -> @Sendable () async throws -> SafariApprovalSourceSnapshot? {
        { [weak self, repository] in
            do { return try await repository.safariApprovalSourceSnapshot() }
            catch {
                await self?.reconcileLoadPresentation()
                throw error
            }
        }
    }
#endif

    public nonisolated func validateWalletInput(_ input: String) async -> InputValidationResult {
        await WalletKeyPreparation.validateWalletInput(input)
    }

    public func createWallet(access: WalletAccessSession) async throws -> WalletSnapshot {
        try validateManagementAccess(access)
        let token = try await requireValidStore()
        let prepared = try await repository.prepareNewWallet(input: nil, inputPassword: nil)
        let wallet = try await commit(access: access, validityToken: token) { [repository] willMutate, validate in
            try await repository.saveNewWallet(prepared, willMutateSource: willMutate, validateAccess: validate)
        }
        if !Task.isCancelled, let encryptedMaterialDigest = wallet.encryptedMaterialDigest {
            let binding = WalletSecretExportBinding(
                walletID: prepared.walletID, account: nil, kind: .mnemonic,
                sourceDigest: Data(SHA256.hash(data: prepared.data)),
                credentialDigest: prepared.credentialDigest, storeEpoch: token.epoch
            )
            initialBackupBindings[wallet.id] = InitialBackupAuthorization(
                encryptedMaterialDigest: encryptedMaterialDigest,
                binding: binding,
                challenge: WalletAuthenticationChallenge(
                    authorityID: authorityID, purpose: .secretExport(binding),
                    deadline: clock() + WalletAuthenticationChallenge.standaloneLifetime, clock: clock
                ),
                access: access
            )
        }
        return wallet
    }

    public func addWallet(input: String, inputPassword: String?, access: WalletAccessSession) async throws -> WalletSnapshot {
        try validateManagementAccess(access)
        let token = try await requireValidStore()
        let prepared = try await repository.prepareNewWallet(input: input, inputPassword: inputPassword)
        return try await commit(access: access, validityToken: token) { [repository] willMutate, validate in
            try await repository.saveNewWallet(prepared, willMutateSource: willMutate, validateAccess: validate)
        }
    }

    func rename(_ wallet: WalletSnapshot, account: WalletAccount?, to name: String, access: WalletAccessSession) async throws {
        try validateManagementAccess(access)
        guard let metadata else { throw Error.keychainAccessFailure }
        try await metadata.rename(wallet, account: account, to: name) { [authorityID, repository] in
            try repository.validateRenameTarget(wallet: wallet, account: account)
            try Task.checkCancellation()
            guard access.validateCredentials(for: authorityID) else { throw WalletCredentialError.authorizationUnavailable }
        }
    }

    public func update(wallet: WalletSnapshot, enabledAccounts: [WalletAccount], access: WalletAccessSession) async throws {
        try validateManagementAccess(access)
        let token = try await requireValidStore()
        let additions: WalletRepository.PreparedAccountAdditions?
        do {
            additions = try await repository.prepareAccountAdditions(wallet: wallet, enabledAccounts: enabledAccounts)
        } catch {
            await recoverAfterFailure(error, wallet: wallet, access: access)
            try Task.checkCancellation()
            throw error
        }
        _ = try await commit(access: access, validityToken: token, editing: wallet) { [repository] willMutate, validate in
            try await repository.update(wallet: wallet, enabledAccounts: enabledAccounts, additions: additions, willMutateSource: willMutate, validateAccess: validate)
        }
    }

    public func update(wallet: WalletSnapshot, removeAccounts: [WalletAccount], access: WalletAccessSession) async throws {
        guard !wallet.accounts.isEmpty else { throw Error.invalidInput }
        _ = try await commit(access: access, editing: wallet) { [repository] willMutate, validate in
            try await repository.update(wallet: wallet, removeAccounts: removeAccounts, willMutateSource: willMutate, validateAccess: validate)
        }
    }

    public func delete(wallet: WalletSnapshot, requiringSoleAccount account: WalletAccount? = nil, access: WalletAccessSession) async throws {
        try validateManagementAccess(access)
        let token = try await requireValidStore()
        do {
            let prepared = try await repository.prepareDeletion(wallet: wallet)
            _ = try await commit(access: access, validityToken: token) { [repository] willMutate, validate in
                try await repository.delete(prepared, requiringSoleAccount: account, willMutateSource: willMutate, validateAccess: validate)
            }
            metadata?.removeNames(forDeletedWalletID: wallet.id)
        } catch Error.lastAccountChanged {
            await reloadAfterSourceChange(access: access)
            throw Error.lastAccountChanged
        }
    }


    public func previewSession(wallet: WalletSnapshot, access: WalletAccessSession) async throws -> WalletPreviewSession {
        try validateManagementAccess(access)
        let token = try await requireValidStore()
        let session: WalletPreviewSession
        do {
            session = try await repository.previewSession(wallet: wallet, access: access, authorityID: authorityID) { [weak self] in
                await self?.recoverAfterFailure(Error.accountSourceChanged, wallet: wallet, access: access)
            }
        } catch Error.accountSourceChanged {
            await recoverAfterFailure(Error.accountSourceChanged, wallet: wallet, access: access)
            throw Error.accountSourceChanged
        }
        do {
            try validity.validate(token)
            try Task.checkCancellation()
            return session
        } catch {
            session.invalidate()
            throw error
        }
    }

    public func makeExportChallenge(
        wallet: WalletSnapshot,
        account: WalletAccount? = nil,
        kind: WalletSecretExport
    ) async throws -> WalletAuthenticationChallenge {
        let token = try await exportToken(for: wallet)
        let binding: WalletSecretExportBinding
        do {
            binding = try await repository.exportBinding(wallet: wallet, account: account, kind: kind, token: token)
        } catch {
            switch error {
            case Error.keychainAccessFailure, WalletKeyStoreError.accountNotFound:
                if token.isCurrent, walletPresentation.contains(wallet), account.map(wallet.hasAccountMatching) != false {
                    await reloadAfterSourceChange()
                }
            default: break
            }
            throw error
        }
        try validity.validate(token)
        try Task.checkCancellation()
        return WalletAuthenticationChallenge(
            authorityID: authorityID, purpose: .secretExport(binding),
            deadline: clock() + WalletAuthenticationChallenge.standaloneLifetime, clock: clock
        )
    }

    public func takeInitialBackupAuthorization(wallet: WalletSnapshot) -> WalletAuthenticationGrant? {
        guard isStoreReady, walletPresentation.contains(wallet),
              let initial = initialBackupBindings.removeValue(forKey: wallet.id),
              initial.encryptedMaterialDigest == wallet.encryptedMaterialDigest,
              initial.binding.storeEpoch == validity.snapshot.epoch else { return nil }
        let binding = initial.binding
        let repository = repository
        let authorityID = authorityID
        return initial.challenge.issueGrant(for: authorityID, credentialIdentity: .init(status: {
            initial.access.validateCredentials(for: authorityID) && (try? repository.sourceMatches(binding)) == true ? .current : .changed
        }))
    }

    public func exportPrivateKey(
        wallet: WalletSnapshot,
        account: WalletAccount? = nil,
        authorization: WalletAuthenticationGrant
    ) async throws -> WalletExportedSecret {
        let token = try await exportToken(for: wallet)
        let descriptor = account.map { WalletAccountDescriptor(walletID: wallet.id, account: $0) }
        guard let binding = try authorization.consumeExport(
            authorityID: authorityID, walletID: wallet.id, account: descriptor, kind: .privateKey, validating: token.acceptsExport
        ) else { throw Error.keychainAccessFailure }
        let secret = try await repository.exportPrivateKey(wallet: wallet, account: account, binding: .init(source: binding, validity: token))
        return try validateExport(secret, validityToken: token)
    }

    public func exportMnemonic(wallet: WalletSnapshot, authorization: WalletAuthenticationGrant) async throws -> WalletExportedSecret {
        let token = try await exportToken(for: wallet)
        guard let binding = try authorization.consumeExport(
            authorityID: authorityID, walletID: wallet.id, account: nil, kind: .mnemonic, validating: token.acceptsExport
        ) else { throw Error.keychainAccessFailure }
        let secret = try await repository.exportMnemonic(wallet: wallet, binding: .init(source: binding, validity: token))
        return try validateExport(secret, validityToken: token)
    }

    private func validateExport(_ secret: WalletExportedSecret, validityToken: WalletStoreValidity.Token) throws -> WalletExportedSecret {
        do {
            try Task.checkCancellation()
            try validity.validate(validityToken)
            return secret
        } catch {
            secret.invalidate()
            throw error
        }
    }

    public func validateCurrentExport(_ secret: WalletExportedSecret, forCopy: Bool = false) async throws -> Bool {
        let initial = validity.snapshot
        guard canExportWallets, let binding = secret.activeBinding(in: validity) else { return false }
        var checked = initial
        while true {
            let result = await awaitBackgroundOperation { [repository] in
                Result { try repository.sourceMatches(binding, reportMissingPassword: forCopy) }
            }
            guard let result, !Task.isCancelled, canExportWallets, secret.activeBinding(in: validity) != nil else { return false }
            if case .success(false) = result { return false }
            let current = validity.snapshot
            guard current.epoch == initial.epoch else { return false }
            if current.revision == checked.revision && current.externalChangeRevision == checked.externalChangeRevision {
                return try result.get()
            }
            checked = current
        }
    }

    nonisolated static func privateKeyImport(from input: String) -> PrivateKeyImport? {
        WalletKeyPreparation.privateKeyImport(from: input)
    }

    private func commit(
        access: WalletAccessSession,
        validityToken: WalletStoreValidity.Token? = nil,
        editing walletToEdit: WalletSnapshot? = nil,
        _ operation: @Sendable (_ willMutateSource: @Sendable () throws -> Void, _ validateAccess: @Sendable () throws -> Void) async throws -> WalletSnapshot
    ) async throws -> WalletSnapshot {
        defer { reconcileLoadPresentation() }
        try validateManagementAccess(access)
        let authorityID = authorityID
        let token: WalletStoreValidity.Token
        if let validityToken { token = validityToken }
        else { token = try await requireValidStore() }
        try validity.validate(token)
#if os(iOS) || os(visionOS)
        guard let approvalVaultHost else { throw Error.keychainAccessFailure }
        let repository = self.repository
        let editingWalletID = walletToEdit.flatMap { $0.accounts.isEmpty ? nil : $0.id }
        let edit = editingWalletID.flatMap { validity.snapshot.checks[$0] }
#endif
        let validate: @Sendable () throws -> Void = { [validity] in
            try Task.checkCancellation()
            try validity.validate(token)
#if os(iOS) || os(visionOS)
            if editingWalletID != nil {
                guard let edit else { throw Error.invalidInput }
                guard edit.result == .verified, try repository.sourceIsCurrent(edit.material) else {
                    throw Error.unreadableBackup
                }
            }
#endif
            guard access.validateCredentials(for: authorityID) else { throw WalletCredentialError.authorizationUnavailable }
        }
        let wallet: WalletSnapshot
        do {
#if os(iOS) || os(visionOS)
            wallet = try await approvalVaultHost.performSourceMutation { willMutate in
                try await operation(willMutate, validate)
            }
#else
            wallet = try await operation({}, validate)
#endif
        } catch {
            _ = access.validateCredentials(for: authorityID)
            if case Error.lastAccountChanged = error { throw error }
            await recoverAfterFailure(error, wallet: walletToEdit, access: access)
            throw error
        }
        if let latest = validity.takePendingMutation() { apply(latest) }
        notifications.postMutation()
        let current = validity.snapshot
        if current.isValid, published.store?.externalChangeRevision != current.externalChangeRevision {
            _ = await sharedReload()
        }
        return wallet
    }

    private func reloadAfterSourceChange(access: WalletAccessSession? = nil) async {
        validity.noteExternalChange()
        if let access, !access.permitsAuthenticatedPresentation(for: authorityID) {
            publishLocalChange()
            return
        }
        _ = await sharedReload()
    }

    private func recoverAfterFailure(_ error: Swift.Error, wallet: WalletSnapshot?, access: WalletAccessSession) async {
        if let wallet, isStoreReady, currentWallet(id: wallet.id)?.hasSameAccountSource(as: wallet) == true {
            switch error {
            case Error.unreadableBackup where verification(of: wallet) != .verified:
                if !Task.isCancelled, access.permitsAuthenticatedPresentation(for: authorityID) {
                    _ = await sharedReload()
                    return
                }
            case Error.unreadableBackup, Error.accountSourceChanged, WalletKeyStoreError.accountNotFound:
                await reloadAfterSourceChange(access: access)
                return
            default: break
            }
        }
        switch await repository.retireStalePreviews() {
        case .current: break
        case .changed: await reloadAfterSourceChange(access: access)
        case .inactive: publishLocalChange()
        }
    }

    private func validateManagementAccess(_ access: WalletAccessSession) throws {
        try Task.checkCancellation()
        guard access.validateCredentials(for: authorityID) else { throw WalletCredentialError.authorizationUnavailable }
    }

    @discardableResult
    private func apply(_ state: WalletRepository.State) -> Bool {
        guard state.revision >= (published.store?.revision ?? 0) else { return false }
        published = PublishedSnapshot(store: state, load: published.load)
        let currentWalletIDs = Set(wallets.map(\.id))
        initialBackupBindings = initialBackupBindings.filter {
            currentWalletIDs.contains($0.key) && $0.value.challenge.isPending(for: authorityID)
        }
        return true
    }

    private func startObservingExternalChanges() {
        guard !isObservingExternalChanges else { return }
        isObservingExternalChanges = true
        notifications.startObserving(self, #selector(externalWalletStoreChanged(_:)))
    }

    func waitForNamesReload() async { await metadata?.waitForRefresh() }

    @objc nonisolated private func externalWalletStoreChanged(_ notification: Notification) {
        guard notifications.isExternalChange(notification) else { return }
        if notification.name == .walletNamesChanged {
            Task { @MainActor [weak self] in self?.metadata?.refresh() }
            return
        }
        handleExternalWalletStoreChange()
    }

    @discardableResult
    nonisolated func handleExternalWalletStoreChange() -> Task<Void, Never> {
        repository.validity.noteExternalChange()
        if Thread.isMainThread {
            return MainActor.assumeIsolated { scheduleExternalReload() }
        }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            await scheduleExternalReload().value
        }
    }

    private func scheduleExternalReload() -> Task<Void, Never> {
        NotificationCenter.default.post(name: .walletStoreChanged, object: self)
        externalReload?.cancel()
        let task = Task { [weak self] in _ = await self?.reloadFromStore() }
        externalReload = task
        return task
    }


}

actor WalletRepository {
    enum LoadResult: Sendable {
        case loaded(State)
        case failed
        case cancelled
    }

    struct State: Sendable {
        let revision: UInt64
        let externalChangeRevision: UInt64
        let wallets: [WalletSnapshot]
    }

    struct Source: Sendable {
        let walletID: String
        let data: Data
        let password: SecretBytes
        let identity: SourceIdentity

        init(walletID: String, data: Data, password: SecretBytes) throws {
            self.walletID = walletID
            self.data = data
            self.password = password
            identity = SourceIdentity(walletID: walletID, sourceDigest: Data(SHA256.hash(data: data)),
                credentialDigest: try password.sha256Digest())
        }

        func invalidate() { password.invalidate() }
    }

    struct SourceIdentity: Equatable, Sendable {
        let walletID: String
        let sourceDigest: Data
        let credentialDigest: Data

        func matches(_ binding: WalletSecretExportBinding) -> Bool {
            walletID == binding.walletID && sourceDigest == binding.sourceDigest &&
                credentialDigest == binding.credentialDigest
        }
    }

    struct MaterialIdentity: Equatable, Sendable {
        let walletID: String
        let isMnemonic: Bool
        let encryptedMaterialDigest: Data
        let credentialDigest: Data
    }

    struct SigningAttempt: Sendable {
        let sourceIdentity: SourceIdentity?
        let result: Result<WalletSigningOutput, WalletSigningFailure>
    }

    private struct PreparedSigningKey: Sendable {
        let sourceIdentity: SourceIdentity
        let result: Result<WalletPrivateKey, WalletSigningFailure>
    }

    struct SigningKeyDerivation: Sendable {
        let derive: @Sendable (Source, WalletAccount) async throws -> WalletPrivateKey

        static let live = SigningKeyDerivation(derive: { source, account in
            try await WalletKeyPreparation.privateKey(source, account: account)
        })
    }

    struct PreparedCreation: Sendable {
        let walletID: String
        let data: Data
        let credentialDigest: Data
    }

    struct PreparedDeletion: Sendable {
        let wallet: WalletSnapshot
        let sourceIdentity: SourceIdentity
    }

    struct PreparedAccountAdditions: Sendable {
        fileprivate enum SourceBinding: Sendable {
            case repair(SourceIdentity)
            case edit(MaterialIdentity)
        }
        fileprivate let binding: SourceBinding
        fileprivate let accounts: [WalletAccount]
    }

    private struct PreparedSave {
        let wallet: WalletSnapshot
        let data: Data
        let wallets: [WalletSnapshot]
        let records: [WalletRecord]
        let credential: SecretBytes?
    }

    private nonisolated let keychain: Keychain
    private let walletSourceMutator: any WalletSourceMutating
    private let keyDerivation: SigningKeyDerivation
    private var revision: UInt64 = 0
    nonisolated let validity = WalletStoreValidity()
    private struct PreviewReference {
        weak var session: WalletPreviewSession?
        let wallet: WalletSnapshot
    }
    private var previewSessions = [UUID: PreviewReference]()

    init(
        keychain: Keychain,
        walletSourceMutator: (any WalletSourceMutating)? = nil,
        keyDerivation: SigningKeyDerivation = .live
    ) {
        self.keychain = keychain
        self.walletSourceMutator = walletSourceMutator ?? UnavailableWalletSourceMutator()
        self.keyDerivation = keyDerivation
    }

    func load() -> LoadResult {
        do {
            return .loaded(try reload())
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }

    func reload() throws -> State {
        let observed = validity.snapshot.externalChangeRevision
        let loaded: [WalletSnapshot]
        do {
            loaded = try readValidWalletRecords(checkReadability: true).map { WalletSnapshot($0.wallet) }
            try Task.checkCancellation()
        } catch {
            let status = validity.snapshot.status
            if case .loaded(.corrupt(let recovery)) = status, !recovery.isEmpty {
                revalidatePreviews(against: recovery.map(\.wallet))
            } else if retireStalePreviews() == .changed, case .loaded(.unavailable) = status {
                validity.noteExternalChange()
            }
            throw error
        }
        revalidatePreviews(against: loaded)
        revision &+= 1
        validity.recordLoad(.valid, revision: revision, observedExternalChange: observed)
        return State(revision: revision, externalChangeRevision: observed, wallets: loaded)
    }

    private typealias WalletRecord = (wallet: WalletContainer, data: Data)

    private func readValidWalletRecords(checkReadability: Bool = false) throws -> [WalletRecord] {
        let observed = validity.snapshot.externalChangeRevision
        var foundCorruption = false
        let loaded: [WalletRecord]
        do {
            loaded = try readWalletRecords(foundCorruption: &foundCorruption)
            try Task.checkCancellation()
#if os(iOS) || os(visionOS)
            if checkReadability {
                let password = loaded.isEmpty ? nil : try? keychain.readPasswordSecret()
                defer { password?.invalidate() }
                try checkWallets(loaded, password: password, reusing: validity.snapshot.checks, checkCancellation: Task.checkCancellation)
            }
#endif
        } catch is CancellationError {
            if foundCorruption {
                revision &+= 1
                validity.recordLoad(.corrupt(recoveryWallets: []), revision: revision, observedExternalChange: observed)
            }
            throw CancellationError()
        } catch {
            revision &+= 1
            let outcome: WalletStoreValidity.LoadOutcome = foundCorruption || error as? WalletsManager.LoadFailure == .corrupt
                ? .corrupt(recoveryWallets: []) : .unavailable
            validity.recordLoad(outcome, revision: revision, observedExternalChange: observed)
            throw error
        }
        if foundCorruption {
            let recoveryWallets = loaded.map {
                WalletStoreValidity.RecoveryWallet(wallet: WalletSnapshot($0.wallet), sourceDigest: Data(SHA256.hash(data: $0.data)))
            }
            revision &+= 1
            validity.recordLoad(.corrupt(recoveryWallets: recoveryWallets), revision: revision, observedExternalChange: observed)
            throw WalletsManager.LoadFailure.corrupt
        }
        try Task.checkCancellation()
        return loaded
    }

    private func readWalletRecords(foundCorruption: inout Bool) throws -> [WalletRecord] {
        try Task.checkCancellation()
        let walletIDs = try keychain.readAllWalletIDs()
        guard Set(walletIDs).count == walletIDs.count else { throw WalletsManager.LoadFailure.corrupt }
        var loaded = [WalletRecord]()
        loaded.reserveCapacity(walletIDs.count)
        for id in walletIDs {
            try Task.checkCancellation()
            let data: Data
            do {
                guard let stored = try keychain.readWalletData(id: id) else { throw WalletsManager.LoadFailure.unavailable }
                data = stored
            } catch WalletCredentialError.failedToRead(errSecDecode) {
                foundCorruption = true
                continue
            }
            guard let wallet = WalletContainer(validating: id, data: data) else {
                foundCorruption = true
                continue
            }
            loaded.append((wallet, data))
        }
        return loaded
    }

    private func prepareSave(_ wallet: WalletContainer, data: Data) throws -> PreparedSave {
        let current = try readValidWalletRecords()
        lazy var existing = WalletAccountCatalog(wallets: current.map(\.wallet))
        var replacement = current
        let index = replacement.firstIndex { $0.wallet.id == wallet.id } ?? replacement.endIndex
        if index == replacement.endIndex {
            replacement.append((wallet, data))
        } else {
            replacement[index] = (wallet, data)
        }
        let wallets = replacement.map { WalletSnapshot($0.wallet) }
        let proposed = WalletAccountCatalog(snapshots: wallets)
        guard proposed.isValid ||
              (proposed.hasValidAccounts && Set(proposed.accounts).isSubset(of: Set(existing.accounts)))
        else { throw WalletsManager.Error.invalidInput }
        let credential: SecretBytes?
#if os(iOS) || os(visionOS)
        guard let password = try keychain.readPasswordSecret() else { throw WalletsManager.Error.keychainAccessFailure }
        credential = password
        func size(_ catalog: WalletAccountCatalog, _ records: [(wallet: WalletContainer, data: Data)]) throws -> SafariApprovalVault.PublicationSize {
            try SafariApprovalVault.publicationSize(source: .init(
                catalog: catalog, password: password,
                wallets: approvalWalletRecords(records)
            ))
        }
        let proposedSize = try size(proposed, replacement)
        if !proposedSize.fitsCapacity {
            guard Set(proposed.accounts).isStrictSubset(of: Set(existing.accounts)),
                  try proposedSize.doesNotExceed(size(existing, current)) else {
                throw SafariApprovalVault.Error.payloadTooLarge
            }
        }
#else
        credential = nil
#endif
        return PreparedSave(wallet: wallets[index], data: data, wallets: wallets, records: replacement, credential: credential)
    }

    func prepareNewWallet(input: String?, inputPassword: String?) async throws -> PreparedCreation {
        guard let password = try keychain.readPasswordSecret() else {
            throw WalletsManager.Error.keychainAccessFailure
        }
        defer { password.invalidate() }
        return try await withTaskCancellationHandler {
            do { return try await WalletKeyPreparation.prepareNewWallet(input: input, inputPassword: inputPassword, password: password) }
            catch { try Task.checkCancellation(); throw error }
        } onCancel: {
            password.invalidate()
        }
    }

    func saveNewWallet(_ prepared: PreparedCreation, willMutateSource: @Sendable () throws -> Void,
                      validateAccess: @Sendable () throws -> Void) throws -> WalletSnapshot {
        let observed = validity.snapshot
        let saved = try walletSourceMutator.perform(preparing: {
            try Task.checkCancellation()
            guard let password = try keychain.readPasswordSecret() else { throw WalletsManager.Error.keychainAccessFailure }
            defer { password.invalidate() }
            guard try password.sha256Digest() == prepared.credentialDigest,
                  try keychain.readWalletData(id: prepared.walletID) == nil,
                  let wallet = walletContainer(id: prepared.walletID, data: prepared.data) else {
                throw WalletsManager.Error.keychainAccessFailure
            }
            return PreparedWalletSourceMutation(payload: try prepareSave(wallet, data: prepared.data), authorityRemovals: [])
        }, beforeCommit: {
            try validateAccess()
            try willMutateSource()
        }) { save in
            try Task.checkCancellation()
            try validateAccess()
            try keychain.saveWallet(id: save.wallet.id, data: save.data)
            recordMutation(orderedAfterInsertion(save.wallets), observedExternalChange: observed.externalChangeRevision)
            return save
        }
        checkCommittedWallets(saved.records, credential: saved.credential, previous: observed)
        return saved.wallet
    }

    private func orderedAfterInsertion(_ wallets: [WalletSnapshot]) -> [WalletSnapshot] {
        guard wallets.count > 1, let ids = try? keychain.readAllWalletIDs(),
              ids.count == wallets.count, !ids.elementsEqual(wallets.lazy.map(\.id)) else { return wallets }
        var byID = Dictionary(uniqueKeysWithValues: wallets.map { ($0.id, $0) })
        let ordered = ids.compactMap { byID.removeValue(forKey: $0) }
        return byID.isEmpty ? ordered : wallets
    }

    func prepareDeletion(wallet: WalletSnapshot) async throws -> PreparedDeletion {
        let source = try source(walletID: wallet.id, missingWalletError: .lastAccountChanged)
        defer { source.invalidate() }
        return try await withTaskCancellationHandler {
            do { return try await WalletKeyPreparation.prepareDeletion(source, confirmed: wallet) }
            catch { try Task.checkCancellation(); throw error }
        } onCancel: {
            source.invalidate()
        }
    }

    func delete(_ prepared: PreparedDeletion, requiringSoleAccount account: WalletAccount? = nil, willMutateSource: @Sendable () throws -> Void,
                validateAccess: @Sendable () throws -> Void) throws -> WalletSnapshot {
        let observed = validity.snapshot
        let (retained, credential) = try walletSourceMutator.perform(preparing: {
            try Task.checkCancellation()
            if let account, prepared.wallet.accounts.count != 1 || !prepared.wallet.hasAccountMatching(account) {
                throw WalletsManager.Error.lastAccountChanged
            }
            let records = try readValidWalletRecords()
            let record = records.first { $0.wallet.id == prepared.wallet.id }
            guard let credential = try matchingCredential(prepared.sourceIdentity, walletData: record?.data) else {
                guard account == nil, let record, prepared.wallet.matchesDisplayedWallet(WalletSnapshot(record.wallet)) else {
                    throw WalletsManager.Error.lastAccountChanged
                }
                throw WalletsManager.Error.keychainAccessFailure
            }
            let retained = records.filter { $0.wallet.id != prepared.wallet.id }
            return PreparedWalletSourceMutation(payload: (retained, credential), authorityRemovals: [.wallet(id: prepared.wallet.id)])
        }, beforeCommit: {
            try validateAccess()
            try willMutateSource()
        }) { inventory in
            try Task.checkCancellation()
            try validateAccess()
            try keychain.removeWallet(id: prepared.wallet.id)
            recordMutation(inventory.0.map { WalletSnapshot($0.wallet) }, observedExternalChange: observed.externalChangeRevision)
            return inventory
        }
        checkCommittedWallets(retained, credential: credential, previous: observed)
        return prepared.wallet
    }

    func prepareAccountAdditions(wallet: WalletSnapshot, enabledAccounts: [WalletAccount]) async throws -> PreparedAccountAdditions? {
        let originalKeys = Set(wallet.accounts.map(\.previewAccountKey))
        let added = enabledAccounts.filter { !originalKeys.contains($0.previewAccountKey) }
        guard !added.isEmpty else { return nil }
        guard wallet.isMnemonic, Set(added.map(\.previewAccountKey)).count == added.count,
              WalletAccountCatalog(accounts: added.map { WalletAccountDescriptor(walletID: wallet.id, account: $0) }).isValid
        else { throw WalletsManager.Error.invalidInput }
        let source = try source(walletID: wallet.id, missingWalletError: .accountSourceChanged)
        defer { source.invalidate() }
        return try await withTaskCancellationHandler {
            try await WalletKeyPreparation.prepareAccountAdditions(source, wallet: wallet, accounts: added)
        } onCancel: {
            source.invalidate()
        }
    }

    func update(wallet: WalletSnapshot, enabledAccounts: [WalletAccount], additions: PreparedAccountAdditions? = nil,
                willMutateSource: @Sendable () throws -> Void,
                validateAccess: @Sendable () throws -> Void) throws -> WalletSnapshot {
        try update(wallet: wallet, willMutateSource: willMutateSource, validateAccess: validateAccess) { current, data in
            let originalKeys = Set(wallet.accounts.map(\.previewAccountKey))
            let requested = enabledAccounts.filter { !originalKeys.contains($0.previewAccountKey) }
            guard (additions?.accounts ?? []) == requested else { throw WalletsManager.Error.keychainAccessFailure }
            switch additions?.binding {
            case .repair(let source):
                guard wallet.accounts.isEmpty, source.walletID == wallet.id,
                      try sourceIsCurrent(source, walletData: data) else { throw WalletsManager.Error.keychainAccessFailure }
                return requested
            case .edit(let material):
                guard try sourceIsCurrent(material, wallet: current) else {
                    throw WalletsManager.Error.keychainAccessFailure
                }
            case nil: break
            }
            guard !current.accounts.isEmpty, !wallet.accounts.isEmpty else { throw WalletsManager.Error.invalidInput }
            let enabledKeys = Set(enabledAccounts.map(\.previewAccountKey))
            let disabled = wallet.accounts.filter { !enabledKeys.contains($0.previewAccountKey) }
            let retained = try retainedAccounts(in: current, removing: disabled)
            guard !requested.isEmpty else { return retained }
            let existing = Dictionary(grouping: retained, by: \.previewAccountKey)
            let added = try requested.filter { account in
                guard let matches = existing[account.previewAccountKey] else { return true }
                guard matches.allSatisfy({ $0.normalizedPreviewAddress == account.normalizedPreviewAddress }) else {
                    throw WalletsManager.Error.accountSourceChanged
                }
                return false
            }
            return retained + added
        }
    }

    func update(wallet: WalletSnapshot, removeAccounts: [WalletAccount], willMutateSource: @Sendable () throws -> Void,
                validateAccess: @Sendable () throws -> Void) throws -> WalletSnapshot {
        try update(wallet: wallet, willMutateSource: willMutateSource, validateAccess: validateAccess) { current, _ in
            try retainedAccounts(in: current, removing: removeAccounts)
        }
    }

    private func retainedAccounts(in current: WalletContainer, removing accounts: [WalletAccount]) throws -> [WalletAccount] {
        let targets = Dictionary(grouping: accounts, by: \.previewAccountKey)
        return try current.accounts.filter { account in
            guard let selected = targets[account.previewAccountKey] else { return true }
            guard selected.allSatisfy({ $0.normalizedPreviewAddress == account.normalizedPreviewAddress }) else {
                throw WalletKeyStoreError.accountNotFound
            }
            return false
        }
    }

    private func update(wallet: WalletSnapshot, willMutateSource: @Sendable () throws -> Void,
                        validateAccess: @Sendable () throws -> Void,
                        accounts: (WalletContainer, Data) throws -> [WalletAccount]) throws -> WalletSnapshot {
        let observed = validity.snapshot
#if os(iOS) || os(visionOS)
        try validateAccess()
#endif
        let saved = try walletSourceMutator.perform(preparing: {
            try Task.checkCancellation()
            guard let data = try keychain.readWalletData(id: wallet.id) else { throw WalletsManager.Error.accountSourceChanged }
            guard let current = walletContainer(id: wallet.id, data: data) else {
                throw WalletKeyStoreError.accountNotFound
            }
            let original = WalletSnapshot(current)
            try wallet.validateAccountSource(original)
            let replacement = try accounts(current, data)
            guard !replacement.isEmpty else { throw WalletsManager.Error.invalidInput }
            for account in original.accounts {
                current.key.removeAccountForCoinDerivationPath(coin: account.coin, derivationPath: account.derivationPath)
            }
            for account in replacement {
                current.key.addAccountDerivation(address: account.address, coin: account.coin,
                    derivation: account.derivation, derivationPath: account.derivationPath,
                    publicKey: account.publicKey, extendedPublicKey: account.extendedPublicKey)
            }
            guard let data = current.key.exportJSON() else { throw WalletKeyStoreError.invalidPassword }
            let save = try prepareSave(current, data: data)
            let retained = Set(replacement.map { WalletAccountDescriptor(walletID: wallet.id, account: $0) })
            let removed = original.accounts.filter { !retained.contains(WalletAccountDescriptor(walletID: wallet.id, account: $0)) }
            let removals: [WalletAuthorityRemoval] = removed.isEmpty ? [] : [.accounts(Set(removed.map {
                WalletAccountDescriptor(walletID: wallet.id, account: $0)
            }))]
            return PreparedWalletSourceMutation(payload: save, authorityRemovals: removals)
        }, beforeCommit: {
            try validateAccess()
            try willMutateSource()
        }) { prepared in
            try Task.checkCancellation()
            try validateAccess()
            try keychain.updateWallet(id: prepared.wallet.id, data: prepared.data)
            recordMutation(prepared.wallets, observedExternalChange: observed.externalChangeRevision)
            return prepared
        }
        checkCommittedWallets(saved.records, credential: saved.credential, previous: observed)
        return saved.wallet
    }

    nonisolated func validateRenameTarget(wallet: WalletSnapshot, account: WalletAccount?) throws {
        guard let data = try keychain.readWalletData(id: wallet.id),
              let current = WalletContainer(validating: wallet.id, data: data),
              current.isMnemonic == wallet.isMnemonic,
              account.map({ current.hasAccountMatching($0) }) != false else { throw WalletKeyStoreError.accountNotFound }
    }

    func exportBinding(wallet: WalletSnapshot, account: WalletAccount?, kind: WalletSecretExport, token: WalletStoreValidity.Token) throws -> WalletSecretExportBinding {
        guard kind != .mnemonic || account == nil else { throw WalletsManager.Error.invalidInput }
        guard let data = try keychain.readWalletData(id: wallet.id) else { throw WalletsManager.Error.keychainAccessFailure }
        let sourceDigest = Data(SHA256.hash(data: data))
        if case .recovery(let digest) = token.mode, digest != sourceDigest {
            throw WalletsManager.Error.keychainAccessFailure
        }
        guard let current = WalletContainer(validating: wallet.id, data: data),
              current.key.accountCount > 0 || (token.isRecovery && current.isMnemonic && kind == .mnemonic) else {
            try validity.validate(token)
            throw WalletsManager.Error.unreadableBackup
        }
        try wallet.validateExportSource(current, account: account)
        guard let password = try keychain.readPasswordSecret() else {
            try validity.validate(token)
            throw WalletsManager.Error.unreadableBackup
        }
        defer { password.invalidate() }
        return WalletSecretExportBinding(
            walletID: wallet.id,
            account: account.map { WalletAccountDescriptor(walletID: wallet.id, account: $0) },
            kind: kind,
            sourceDigest: sourceDigest,
            credentialDigest: try password.sha256Digest(), storeEpoch: token.epoch
        )
    }

    nonisolated func sourceMatches(_ binding: WalletSecretExportBinding, reportMissingPassword: Bool = false) throws -> Bool {
        try sourceIsCurrent(SourceIdentity(walletID: binding.walletID,
            sourceDigest: binding.sourceDigest, credentialDigest: binding.credentialDigest),
            walletData: keychain.readWalletData(id: binding.walletID), reportMissingPassword: reportMissingPassword)
    }

    private func rethrowExportFailure(_ error: any Swift.Error, binding: WalletExportedSecret.Binding) throws -> Never {
        try Task.checkCancellation()
        guard error is WalletKeyStoreError, binding.validity.isCurrent else { throw error }
        let matches = Result { try sourceMatches(binding.source) }
        try Task.checkCancellation()
        guard binding.validity.isCurrent, try matches.get() else { throw error }
        throw WalletsManager.Error.unreadableBackup
    }

    func exportPrivateKey(wallet: WalletSnapshot, account: WalletAccount?, binding: WalletExportedSecret.Binding) async throws -> WalletExportedSecret {
        try await exportSecret(walletID: wallet.id, binding: binding) { source in
            try await WalletKeyPreparation.exportPrivateKey(source, expected: wallet, account: account, binding: binding)
        }
    }

    func exportMnemonic(wallet: WalletSnapshot, binding: WalletExportedSecret.Binding) async throws -> WalletExportedSecret {
        try await exportSecret(walletID: wallet.id, binding: binding) { source in
            try await WalletKeyPreparation.exportMnemonic(source, expected: wallet, binding: binding)
        }
    }

    private func exportSecret(
        walletID: String,
        binding: WalletExportedSecret.Binding,
        prepare: @Sendable (Source) async throws -> (value: WalletExportedSecret, identity: SourceIdentity)
    ) async throws -> WalletExportedSecret {
        let source = try source(walletID: walletID)
        defer { source.invalidate() }
        let result = try await withTaskCancellationHandler {
            do { return try await prepare(source) }
            catch { try rethrowExportFailure(error, binding: binding) }
        } onCancel: {
            source.invalidate()
        }
        var transferred = false
        defer { if !transferred { result.value.invalidate() } }
        guard try sourceIsCurrent(result.identity) else { throw WalletsManager.Error.keychainAccessFailure }
        try Task.checkCancellation()
        transferred = true
        return result.value
    }

    func sign(_ operation: ApprovedWalletSigningOperation) async -> SigningAttempt {
        let prepared: PreparedSigningKey
        do {
            let source = try source(walletID: operation.approvedAccount.walletID, account: operation.approvedAccount.account)
            defer { source.invalidate() }
            prepared = await withTaskCancellationHandler {
                await prepareSigningKey(source, account: operation.approvedAccount.account)
            } onCancel: {
                source.invalidate()
            }
        } catch {
            return SigningAttempt(sourceIdentity: nil, result: .failure(.authorizationUnavailable))
        }
        let identity = prepared.sourceIdentity
        switch prepared.result {
        case .failure(let failure):
            return SigningAttempt(sourceIdentity: identity, result: .failure(failure))
        case .success(let key):
            defer { key.invalidate() }
            guard WalletSnapshotValidation.accountMatches(operation.approvedAccount.account, privateKey: key) else {
                return SigningAttempt(sourceIdentity: identity, result: .failure(.failedToSign))
            }
            let result = operation.sign(with: key, validatingSource: {
                (try? sourceIsCurrent(identity)) == true
            })
            return SigningAttempt(sourceIdentity: identity, result: result)
        }
    }

    private func prepareSigningKey(_ source: Source, account: WalletAccount) async -> PreparedSigningKey {
        let identity = source.identity
        let result: Result<WalletPrivateKey, WalletSigningFailure>
        do {
            let key = try await keyDerivation.derive(source, account)
            do { try Task.checkCancellation() }
            catch { key.invalidate(); throw error }
            result = .success(key)
        } catch is CancellationError {
            result = .failure(.authorizationUnavailable)
        } catch WalletKeyStoreError.accountNotFound {
            result = .failure(.authorizationUnavailable)
        } catch {
            result = .failure(Task.isCancelled ? .authorizationUnavailable : .failedToSign)
        }
        return PreparedSigningKey(sourceIdentity: identity, result: result)
    }

    func previewSession(wallet: WalletSnapshot, access: WalletAccessSession, authorityID: UUID,
                        onSourceChanged: @escaping @Sendable () async -> Void = {}) async throws -> WalletPreviewSession {
        let source = try source(walletID: wallet.id, missingWalletError: .accountSourceChanged)
        defer { source.invalidate() }
        guard let current = WalletContainer(validating: wallet.id, data: source.data) else { throw WalletsManager.Error.accountSourceChanged }
        let material = try wallet.validateAccountSource(WalletSnapshot(current))
        guard current.isMnemonic else { throw WalletsManager.Error.invalidInput }
        let identity = MaterialIdentity(walletID: wallet.id, isMnemonic: true, encryptedMaterialDigest: material,
            credentialDigest: source.identity.credentialDigest)
        let result = try await withTaskCancellationHandler {
            do { return try await WalletKeyPreparation.previewWallet(source) }
            catch { try Task.checkCancellation(); throw error }
        } onCancel: {
            source.invalidate()
        }
        var transferred = false
        defer { if !transferred { result.value.invalidate() } }
        guard access.validateCredentials(for: authorityID) else { throw WalletCredentialError.authorizationUnavailable }
        guard try sourceIsCurrent(identity) else { throw WalletsManager.Error.accountSourceChanged }
        try Task.checkCancellation()
        let session = WalletPreviewSession(wallet: result.value, access: access, authorityID: authorityID,
            isCurrent: { [repository = self] in
                guard access.validateCredentials(for: authorityID) else { throw WalletCredentialError.authorizationUnavailable }
                return try repository.sourceIsCurrent(identity)
            }, onSourceChanged: onSourceChanged)
        previewSessions = previewSessions.filter { $0.value.session?.isActive == true }
        previewSessions[UUID()] = PreviewReference(session: session, wallet: wallet)
        transferred = true
        return session
    }

    private func checkCommittedWallets(_ records: [WalletRecord], credential: SecretBytes?, previous: WalletStoreValidity.Snapshot) {
#if os(iOS) || os(visionOS)
        _ = try? checkWallets(records, password: credential, reusing: previous.checks)
#endif
        credential?.invalidate()
        if !previewSessions.isEmpty {
            revalidatePreviews(against: records.map { WalletSnapshot($0.wallet) })
        }
    }

#if os(iOS) || os(visionOS)
    @discardableResult
    private func checkWallets(_ records: [WalletRecord], password: SecretBytes?,
                              reusing previous: [String: WalletStoreValidity.WalletCheck],
                              checkCancellation: () throws -> Void = {}) throws -> Bool {
        guard let password else { return validity.updateChecks([:]) }
        let credential = try password.sha256Digest()
        var checks = [String: WalletStoreValidity.WalletCheck]()
        for (wallet, data) in records where wallet.key.accountCount > 0 {
            try checkCancellation()
            let digest = Data(SHA256.hash(data: data))
            if let check = previous[wallet.id], check.sourceDigest == digest, check.material.credentialDigest == credential,
               check.result == .verified {
                checks[wallet.id] = check
                continue
            }
            guard let encrypted = wallet.encryptedMaterialDigest else { continue }
            let material = MaterialIdentity(walletID: wallet.id, isMnemonic: wallet.isMnemonic,
                encryptedMaterialDigest: encrypted, credentialDigest: credential)
            let result = try WalletSnapshotValidation.visitOwnedAccountKeys(wallet, password: password, checkCancellation: checkCancellation)
            checks[wallet.id] = .init(wallet: WalletSnapshot(wallet), sourceDigest: digest, material: material, result: result)
        }
        try checkCancellation()
        return validity.updateChecks(checks)
    }

    private func approvalWalletRecords(_ records: [WalletRecord]) -> [SafariApprovalWalletRecord] {
        records.compactMap { record in
            guard record.wallet.key.accountCount > 0 else { return nil }
            return SafariApprovalWalletRecord(walletID: record.wallet.id, storedKeyJSON: record.data)
        }
    }

    func safariApprovalSourceSnapshot() throws -> SafariApprovalSourceSnapshot? {
        try Task.checkCancellation()
        guard let password = try keychain.readPasswordSecret() else {
            if validity.updateChecks([:]) { WalletStoreSync.postLocalChange() }
            return nil
        }
        var transferred = false
        defer { if !transferred { password.invalidate() } }
        let records = try readValidWalletRecords()
        let catalog = WalletAccountCatalog(wallets: records.map(\.wallet))
        try Task.checkCancellation()
        guard catalog.fitsAccountLimit else { throw WalletsManager.Error.invalidInput }
        let wallets = approvalWalletRecords(records)
        if try checkWallets(records, password: password, reusing: validity.snapshot.checks, checkCancellation: Task.checkCancellation) {
            WalletStoreSync.postLocalChange()
        }
        transferred = true
        return SafariApprovalSourceSnapshot(catalog: catalog, password: password, wallets: wallets,
                                             unavailableWalletIDs: validity.snapshot.unavailableWalletIDs)
    }
#endif

    private func source(walletID: String, account: WalletAccount? = nil,
                        missingWalletError: WalletsManager.Error = .keychainAccessFailure) throws -> Source {
        guard let data = try keychain.readWalletData(id: walletID) else { throw missingWalletError }
        if let account, walletContainer(id: walletID, data: data)?.hasAccountMatching(account) != true {
            throw WalletKeyStoreError.accountNotFound
        }
        guard let password = try keychain.readPasswordSecret() else { throw WalletsManager.Error.keychainAccessFailure }
        return try Source(walletID: walletID, data: data, password: password)
    }

    nonisolated func sourceIsCurrent(_ identity: SourceIdentity) throws -> Bool {
        try sourceIsCurrent(identity, walletData: keychain.readWalletData(id: identity.walletID))
    }

    private nonisolated func sourceIsCurrent(_ identity: SourceIdentity, walletData: Data?, reportMissingPassword: Bool = false) throws -> Bool {
        guard let password = try matchingCredential(identity, walletData: walletData, reportMissingPassword: reportMissingPassword) else { return false }
        password.invalidate()
        return true
    }

    private nonisolated func matchingCredential(_ identity: SourceIdentity, walletData: Data?, reportMissingPassword: Bool = false) throws -> SecretBytes? {
        guard let walletData, Data(SHA256.hash(data: walletData)) == identity.sourceDigest else { return nil }
        guard let password = try keychain.readPasswordSecret() else {
            if reportMissingPassword { throw WalletsManager.Error.unreadableBackup }
            return nil
        }
        return try password.sha256Digest() == identity.credentialDigest ? password : nil
    }

    nonisolated func sourceIsCurrent(_ identity: MaterialIdentity) throws -> Bool {
        guard let data = try keychain.readWalletData(id: identity.walletID),
              let wallet = WalletContainer(validating: identity.walletID, data: data) else { return false }
        return try sourceIsCurrent(identity, wallet: wallet)
    }

    private nonisolated func sourceIsCurrent(_ identity: MaterialIdentity, wallet: WalletContainer) throws -> Bool {
        guard wallet.id == identity.walletID, wallet.isMnemonic == identity.isMnemonic,
              wallet.encryptedMaterialDigest == identity.encryptedMaterialDigest,
              let password = try keychain.readPasswordSecret() else { return false }
        defer { password.invalidate() }
        return try password.sha256Digest() == identity.credentialDigest
    }

    private func recordMutation(_ wallets: [WalletSnapshot], observedExternalChange: UInt64) {
        revision &+= 1
        validity.recordMutation(State(revision: revision, externalChangeRevision: observedExternalChange, wallets: wallets))
    }

    private func revalidatePreviews(against inventory: [WalletSnapshot]) {
        if retireStalePreviews(against: inventory) == .changed {
            validity.noteExternalChange()
        }
    }

    fileprivate func retireStalePreviews(against inventory: [WalletSnapshot]? = nil) -> WalletPreviewSession.SourceCheck {
        var result = WalletPreviewSession.SourceCheck.current
        previewSessions = previewSessions.filter { _, reference in
            guard let session = reference.session, session.isActive else { return false }
            if let inventory, !inventory.contains(where: { $0.hasSameAccountSource(as: reference.wallet) }) {
                session.invalidate()
                return false
            }
            let check = session.revalidateSource()
            if check == .current { return true }
            if result != .changed { result = check }
            return false
        }
        return result
    }

    private func walletContainer(id: String, data: Data) -> WalletContainer? {
        guard let key = WalletStoredKey.importJSON(json: data, requireCompleteAccounts: true) else { return nil }
        return WalletContainer(id: id, key: key)
    }
}

public actor WalletPreviewSession {
    public enum Status: Equatable, Sendable { case active, unavailable, invalidated }
    fileprivate enum SourceCheck { case current, changed, inactive }

    private struct State {
        var wallet: WalletHDWallet?
        var status = Status.active
    }

    private nonisolated let state: Mutex<State>
    private let deriveAccounts: @Sendable (WalletHDWallet, Int) throws -> [WalletAccount]
    private nonisolated let isCurrent: @Sendable () throws -> Bool
    private let onSourceChanged: @Sendable () async -> Void
    private nonisolated let access: WalletAccessSession?
    private nonisolated let invalidationObserver = Mutex<UUID?>(nil)

    init(
        wallet: WalletHDWallet,
        access: WalletAccessSession? = nil,
        authorityID: UUID? = nil,
        isCurrent: @escaping @Sendable () throws -> Bool = { true },
        onSourceChanged: @escaping @Sendable () async -> Void = {},
        deriveAccounts: @escaping @Sendable (WalletHDWallet, Int) throws -> [WalletAccount] = {
            try WalletAccountDerivation.previewAccounts(hdWallet: $0, page: $1, coin: nil)
        }
    ) {
        state = Mutex(State(wallet: wallet))
        self.deriveAccounts = deriveAccounts
        self.isCurrent = isCurrent
        self.onSourceChanged = onSourceChanged
        self.access = access
        if let access, let authorityID {
            let observer = access.observeInvalidation(for: authorityID) { [weak self] in self?.invalidate() }
            invalidationObserver.withLock { $0 = observer }
        }
    }

    public func previewAccounts(page: Int) async throws -> [WalletAccount] {
        try await checkPageSource()
        guard let wallet = state.withLock({ $0.wallet }) else { throw CancellationError() }
        let accounts = Result { try deriveAccounts(wallet, page) }
        try await checkPageSource()
        return try accounts.get()
    }

    private func checkPageSource() async throws {
        try Task.checkCancellation()
        switch revalidateSource() {
        case .current: return
        case .changed: await onSourceChanged()
        case .inactive: break
        }
        throw CancellationError()
    }

    public nonisolated var status: Status { state.withLock { $0.status } }
    nonisolated var isActive: Bool { status == .active }

    fileprivate nonisolated func revalidateSource() -> SourceCheck {
        guard isActive else { return .inactive }
        do {
            guard try isCurrent() else { return retire(.invalidated) ? .changed : .inactive }
            return isActive ? .current : .inactive
        } catch {
            retire(.unavailable)
            return .inactive
        }
    }

    public nonisolated func invalidate() { retire(.invalidated) }

    @discardableResult
    private nonisolated func retire(_ status: Status) -> Bool {
        let retired = state.withLock { state in
            if state.wallet != nil { state.status = status }
            defer { state.wallet = nil }
            return state.wallet
        }
        retired?.invalidate()
        let observer = invalidationObserver.withLock { observer in
            defer { observer = nil }
            return observer
        }
        if let observer { access?.removeInvalidationObserver(observer) }
        return retired != nil
    }

    deinit { invalidate() }
}

private enum WalletKeyPreparation {
    private static let solanaBase58SecretKeyLengthRange = 32...88
    private static let maxSolanaSecretKeyByteArrayStringLength = 1024
    private static let base58Values = Dictionary(uniqueKeysWithValues:
        "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8.enumerated().map { ($0.element, $0.offset) }
    )
    private static let defaultCoin = WalletCoin.ethereum
    private static let defaultMnemonicCoinDerivations: [(coin: WalletCoin, derivation: WalletDerivation)] = [
        (.ethereum, .default), (.solana, .solanaSolana)
    ]

    @concurrent
    static func validateWalletInput(_ input: String) async -> WalletsManager.InputValidationResult {
        guard WalletImportLimits.acceptsInput(input) else { return .inputTooLarge }
        let trimmed = input.singleSpaced
        if WalletCrypto.isValidMnemonic(mnemonic: trimmed) || privateKeyImport(from: trimmed) != nil { return .valid }
        return input.maybeJSON ? .requiresPassword : .invalid
    }

    @concurrent
    static func prepareNewWallet(input: String?, inputPassword: String?, password: SecretBytes) async throws -> WalletRepository.PreparedCreation {
        try Task.checkCancellation()
        let wallet: WalletContainer
        if let input {
            guard WalletImportLimits.acceptsInput(input) else { throw WalletImportError.limitExceeded }
            let trimmed = input.singleSpaced
            if WalletCrypto.isValidMnemonic(mnemonic: trimmed) {
                wallet = try importMnemonic(trimmed, name: "", encryptPassword: password)
            } else if let imported = privateKeyImport(from: trimmed) {
                defer { imported.privateKey.invalidate() }
                wallet = try importPrivateKey(imported.privateKey, name: "", password: password, coin: imported.coin)
            } else if input.maybeJSON, let inputPassword, let data = input.data(using: .utf8) {
                wallet = try importJSON(data, name: "", password: inputPassword, newPassword: password, coin: defaultCoin)
            } else {
                throw WalletsManager.Error.invalidInput
            }
        } else {
            wallet = try createWallet(name: "", password: password)
        }
        guard let data = wallet.key.exportJSON() else { throw WalletKeyStoreError.invalidKey }
        try Task.checkCancellation()
        return WalletRepository.PreparedCreation(walletID: wallet.id, data: data,
            credentialDigest: try password.sha256Digest())
    }

    @concurrent
    static func prepareDeletion(_ source: WalletRepository.Source, confirmed: WalletSnapshot) async throws -> WalletRepository.PreparedDeletion {
        try Task.checkCancellation()
        let stored = try wallet(source, invalidRecord: WalletsManager.Error.lastAccountChanged)
        let current = WalletSnapshot(stored)
        let approved = Set(confirmed.accounts.map { WalletAccountDescriptor(walletID: confirmed.id, account: $0) })
        guard let digest = confirmed.encryptedMaterialDigest, current.encryptedMaterialDigest == digest,
              current.id == confirmed.id, current.isMnemonic == confirmed.isMnemonic,
              current.accounts.isEmpty == confirmed.accounts.isEmpty,
              current.accounts.allSatisfy({ approved.contains(WalletAccountDescriptor(walletID: current.id, account: $0)) })
        else { throw WalletsManager.Error.lastAccountChanged }
        guard let secret = stored.key.decryptPrivateKey(password: source.password) else { throw WalletKeyStoreError.invalidKey }
        defer { secret.invalidate() }
        try Task.checkCancellation()
        return WalletRepository.PreparedDeletion(wallet: current, sourceIdentity: source.identity)
    }

    @concurrent
    static func prepareAccountAdditions(_ source: WalletRepository.Source, wallet expected: WalletSnapshot,
                                        accounts: [WalletAccount]) async throws -> WalletRepository.PreparedAccountAdditions {
        try Task.checkCancellation()
        let current = try wallet(source, invalidRecord: WalletsManager.Error.accountSourceChanged)
        let encrypted = try expected.validateAccountSource(WalletSnapshot(current))
        let repairing = expected.accounts.isEmpty
        guard current.isMnemonic, current.accounts.isEmpty == repairing,
              let hdWallet = current.key.wallet(password: source.password) else {
            throw WalletsManager.Error.invalidInput
        }
        defer { hdWallet.invalidate() }
        guard try WalletSnapshotValidation.visitMnemonicAccountKeys(accounts, wallet: hdWallet,
                  checkCancellation: { try Task.checkCancellation() }, visit: { _, _ in }) else {
            throw WalletsManager.Error.invalidInput
        }
        let material = WalletRepository.MaterialIdentity(walletID: source.walletID, isMnemonic: true,
            encryptedMaterialDigest: encrypted, credentialDigest: source.identity.credentialDigest)
        return .init(binding: repairing ? .repair(source.identity) : .edit(material), accounts: accounts)
    }

    @concurrent
    static func exportPrivateKey(
        _ source: WalletRepository.Source,
        expected: WalletSnapshot,
        account: WalletAccount?,
        binding: WalletExportedSecret.Binding
    ) async throws -> (value: WalletExportedSecret, identity: WalletRepository.SourceIdentity) {
        let identity = source.identity
        guard identity.matches(binding.source) else { throw WalletsManager.Error.keychainAccessFailure }
        try Task.checkCancellation()
        let wallet = try wallet(source)
        try expected.validateExportSource(wallet, account: account)
        guard let account = account ?? wallet.accounts.first else { throw WalletKeyStoreError.accountNotFound }
        let key = try wallet.privateKey(password: source.password, account: account)
        defer { key.invalidate() }
        guard WalletSnapshotValidation.accountMatches(account, privateKey: key) else {
            throw WalletKeyStoreError.invalidKey
        }
        try Task.checkCancellation()
        return (try WalletExportedSecret.privateKey(key, coin: account.coin, binding: binding), identity)
    }

    @concurrent
    static func exportMnemonic(
        _ source: WalletRepository.Source,
        expected: WalletSnapshot,
        binding: WalletExportedSecret.Binding
    ) async throws -> (value: WalletExportedSecret, identity: WalletRepository.SourceIdentity) {
        let identity = source.identity
        guard identity.matches(binding.source) else { throw WalletsManager.Error.keychainAccessFailure }
        try Task.checkCancellation()
        let wallet = try wallet(source)
        try expected.validateExportSource(wallet, account: nil)
        guard let mnemonic = wallet.key.decryptMnemonicSecret(password: source.password) else { throw WalletKeyStoreError.invalidPassword }
        var transferred = false
        defer { if !transferred { mnemonic.invalidate() } }
        try Task.checkCancellation()
        guard let hdWallet = WalletHDWallet(mnemonic: mnemonic, passphrase: "") else { throw WalletKeyStoreError.invalidKey }
        defer { hdWallet.invalidate() }
        var accounts = wallet.accounts
        if accounts.isEmpty {
            guard binding.validity.isRecovery, let preview = hdWallet.ethereumPreviewAccounts(accountRange: 0..<1) else {
                throw WalletKeyStoreError.invalidKey
            }
            accounts = preview
        }
        guard try WalletSnapshotValidation.visitMnemonicAccountKeys(accounts, wallet: hdWallet,
                  checkCancellation: { try Task.checkCancellation() }, visit: { _, _ in }) else {
            throw WalletKeyStoreError.invalidKey
        }
        try Task.checkCancellation()
        transferred = true
        return (WalletExportedSecret(bytes: mnemonic, binding: binding), identity)
    }

    @concurrent
    static func privateKey(_ source: WalletRepository.Source, account: WalletAccount) async throws -> WalletPrivateKey {
        try Task.checkCancellation()
        let wallet = try wallet(source)
        guard wallet.hasAccountMatching(account) else { throw WalletKeyStoreError.accountNotFound }
        let key = try wallet.privateKey(password: source.password, account: account)
        do { try Task.checkCancellation() }
        catch { key.invalidate(); throw error }
        return key
    }

    @concurrent
    static func previewWallet(_ source: WalletRepository.Source) async throws -> (value: WalletHDWallet, identity: WalletRepository.SourceIdentity) {
        try Task.checkCancellation()
        let wallet = try wallet(source)
        guard let hdWallet = wallet.key.wallet(password: source.password) else { throw WalletsManager.Error.keychainAccessFailure }
        do { try Task.checkCancellation() }
        catch { hdWallet.invalidate(); throw error }
        return (hdWallet, source.identity)
    }

    private static func wallet(_ source: WalletRepository.Source, invalidRecord: any Error = WalletKeyStoreError.invalidKey) throws -> WalletContainer {
        guard let wallet = WalletContainer(validating: source.walletID, data: source.data) else { throw invalidRecord }
        return wallet
    }
    private static func createWallet(name: String, password: SecretBytes) throws -> WalletContainer {
        guard let key = WalletStoredKey(name: name, password: password) else { throw WalletKeyStoreError.invalidKey }
        let id = makeNewWalletId()
        let wallet = WalletContainer(id: id, key: key)
        try addDefaultMnemonicAccounts(to: wallet, password: password)
        return wallet
    }

    private static func importJSON(_ json: Data, name: String, password: String, newPassword: SecretBytes, coin: WalletCoin) throws -> WalletContainer {
        let key = try WalletStoredKey.importUserJSON(json: json)
        let inputPassword = SecretBytes(utf8: password)
        defer { inputPassword.invalidate() }
        guard let data = key.decryptPrivateKey(password: inputPassword) else { throw WalletKeyStoreError.invalidPassword }
        defer { data.invalidate() }
        if data.count != 32, try data.withUnsafeBytes({ BIP39.isValidMnemonic($0) }) {
            return try importMnemonic(data, name: name, encryptPassword: newPassword)
        }
        guard let privateKey = WalletPrivateKey(taking: data) else { throw WalletKeyStoreError.invalidKey }
        defer { privateKey.invalidate() }
        return try importPrivateKey(privateKey, name: name, password: newPassword, coin: coin)
    }

    private static func importPrivateKey(_ privateKey: WalletPrivateKey, name: String, password: SecretBytes, coin: WalletCoin) throws -> WalletContainer {
        guard let newKey = WalletStoredKey.importPrivateKey(privateKey: privateKey, name: name, password: password, coin: coin)
        else { throw WalletKeyStoreError.invalidKey }
        let id = makeNewWalletId()
        let wallet = WalletContainer(id: id, key: newKey)
        _ = try wallet.getAccount(password: password, coin: coin)
        return wallet
    }

    private static func importMnemonic(_ mnemonic: String, name: String, encryptPassword: SecretBytes) throws -> WalletContainer {
        let secret = SecretBytes(utf8: mnemonic)
        defer { secret.invalidate() }
        return try importMnemonic(secret, name: name, encryptPassword: encryptPassword)
    }

    private static func importMnemonic(_ mnemonic: SecretBytes, name: String, encryptPassword: SecretBytes) throws -> WalletContainer {
        guard let key = WalletStoredKey.importHDWallet(mnemonic: mnemonic, name: name, password: encryptPassword, coin: defaultCoin) else { throw WalletKeyStoreError.invalidMnemonic }
        let id = makeNewWalletId()
        let wallet = WalletContainer(id: id, key: key)
        try addDefaultMnemonicAccounts(to: wallet, password: encryptPassword)
        return wallet
    }

    static func privateKeyImport(from input: String) -> WalletsManager.PrivateKeyImport? {
        if let ethereumPrivateKey = ethereumPrivateKeyImport(from: input) {
            return WalletsManager.PrivateKeyImport(privateKey: ethereumPrivateKey, coin: .ethereum)
        }

        if let solanaPrivateKey = solanaPrivateKeyImport(from: input) {
            return WalletsManager.PrivateKeyImport(privateKey: solanaPrivateKey, coin: .solana)
        }

        return nil
    }

    private static func ethereumPrivateKeyImport(from input: String) -> WalletPrivateKey? {
        guard var privateKeyData = WalletCrypto.hexData(string: input) else { return nil }
        defer { privateKeyData.resetBytes(in: 0..<privateKeyData.count) }
        guard WalletCrypto.isValidPrivateKeyData(data: privateKeyData, coin: .ethereum) else { return nil }
        return WalletPrivateKey(data: privateKeyData)
    }

    private static func solanaPrivateKeyImport(from input: String) -> WalletPrivateKey? {
        if solanaBase58SecretKeyLengthRange.contains(input.count),
           let secretKey = decodedSolanaSecretKey(input) {
            return solanaPrivateKeyImport(taking: secretKey)
        }

        if let secretKey = solanaSecretKeyBytes(fromByteArrayString: input) {
            return solanaPrivateKeyImport(taking: secretKey)
        }

        return nil
    }

    private static func decodedSolanaSecretKey(_ input: String) -> SecretBytes? {
        guard input.utf8.count <= solanaBase58SecretKeyLengthRange.upperBound else { return nil }
        let leadingZeros = input.utf8.prefix(while: { $0 == 49 }).count
        var length = 0
        guard let decoded = try? SecretBytes(count: input.utf8.count, initialize: { output in
            output.initializeMemory(as: UInt8.self, repeating: 0)
            for byte in input.utf8 {
                guard let value = base58Values[byte] else { throw WalletKeyStoreError.invalidKey }
                var carry = value
                for index in 0..<length {
                    carry += Int(output[index]) * 58
                    output[index] = UInt8(carry & 0xff)
                    carry >>= 8
                }
                while carry > 0 {
                    output[length] = UInt8(carry & 0xff)
                    length += 1
                    carry >>= 8
                }
            }
        }) else { return nil }
        defer { decoded.invalidate() }
        let count = leadingZeros + length
        guard count == 32 || count == 64 else { return nil }
        return try? decoded.withUnsafeBytes { bytes in
            SecretBytes(count: count) { output in
                output.initializeMemory(as: UInt8.self, repeating: 0)
                for index in 0..<length { output[leadingZeros + index] = bytes[length - index - 1] }
            }
        }
    }

    private static func solanaSecretKeyBytes(fromByteArrayString input: String) -> SecretBytes? {
        guard input.hasPrefix("["),
              input.hasSuffix("]"),
              input.count <= maxSolanaSecretKeyByteArrayStringLength,
              var inputData = input.data(using: .utf8) else { return nil }
        defer { inputData.resetBytes(in: 0..<inputData.count) }
        guard let jsonObject = try? JSONSerialization.jsonObject(with: inputData),
              let values = jsonObject as? [Any],
              values.count == 32 || values.count == 64
        else { return nil }

        return try? SecretBytes(count: values.count) { output in
            for (index, value) in values.enumerated() {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw WalletKeyStoreError.invalidKey
                }
                let byteValue = number.doubleValue
                guard byteValue.rounded() == byteValue, byteValue >= Double(UInt8.min), byteValue <= Double(UInt8.max) else {
                    throw WalletKeyStoreError.invalidKey
                }
                output[index] = UInt8(byteValue)
            }
        }
    }

    private static func solanaPrivateKeyImport(taking secretKey: SecretBytes) -> WalletPrivateKey? {
        switch secretKey.count {
        case 32:
            return WalletPrivateKey(taking: secretKey)
        case 64:
            defer { secretKey.invalidate() }
            guard let seed = try? secretKey.copy(in: 0..<32),
                  let privateKey = WalletPrivateKey(taking: seed) else { return nil }
            let expectedPublicKey = privateKey.publicKeyData(coin: .solana)
            guard (try? secretKey.withUnsafeBytes({ expectedPublicKey.elementsEqual($0.suffix(32)) })) == true else {
                privateKey.invalidate()
                return nil
            }
            return privateKey
        default:
            secretKey.invalidate()
            return nil
        }
    }

    private static func addMnemonicAccounts(to wallet: WalletContainer,
                                     password: SecretBytes,
                                     coinDerivations: [(coin: WalletCoin, derivation: WalletDerivation)]) throws {
        guard wallet.isMnemonic else { return }

        let hdWallet = wallet.key.wallet(password: password)
        defer { hdWallet?.invalidate() }
        for (coin, derivation) in coinDerivations
        where !wallet.accounts.contains(where: { $0.coin == coin && $0.derivation == derivation }) {
            guard wallet.key.accountForCoinDerivation(coin: coin, derivation: derivation, wallet: hdWallet) != nil else {
                throw WalletKeyStoreError.invalidPassword
            }
        }
    }

    private static func addDefaultMnemonicAccounts(to wallet: WalletContainer, password: SecretBytes) throws {
        try addMnemonicAccounts(to: wallet, password: password, coinDerivations: defaultMnemonicCoinDerivations)
    }

    private static func makeNewWalletId() -> String {
        let uuid = UUID().uuidString
        let date = Date().timeIntervalSince1970
        let walletId = "\(uuid)-\(date)"
        return walletId
    }

}

enum WalletAccountDerivation {
    private static let previewAccountsPageSize = 11

    static func previewAccounts(hdWallet: WalletHDWallet, page: Int, coin: WalletCoin?) throws -> [WalletAccount] {
        guard let coin else {
            return try Self.collectPreviewAccounts(coins: [.ethereum, .solana]) { previewCoin in
                try previewAccounts(hdWallet: hdWallet, page: page, coin: previewCoin)
            }
        }

        switch coin {
        case .ethereum:
            guard let range = Self.previewAccountIndexRange(page: page) else { throw WalletsManager.Error.failedToDeriveAccount }
            guard let accounts = hdWallet.ethereumPreviewAccounts(accountRange: range) else { throw WalletsManager.Error.failedToDeriveAccount }
            return accounts
        case .solana:
            return try previewSolanaAccounts(hdWallet: hdWallet, page: page)
        }
    }

    static func collectPreviewAccounts(coins: [WalletCoin],
                                       previewAccountsForCoin: (WalletCoin) throws -> [WalletAccount]) throws -> [WalletAccount] {
        var accountGroups = [[WalletAccount]]()
        var firstError: Swift.Error?

        for coin in coins {
            do {
                accountGroups.append(try previewAccountsForCoin(coin))
            } catch {
                firstError = firstError ?? error
            }
        }

        let accounts = interleaved(accountGroups)
        if accounts.isEmpty, let firstError {
            throw firstError
        }

        return accounts
    }

    private static func interleaved(_ accountGroups: [[WalletAccount]]) -> [WalletAccount] {
        let totalCount = accountGroups.reduce(0) { $0 + $1.count }
        let maxCount = accountGroups.map { $0.count }.max() ?? 0
        var accounts = [WalletAccount]()
        accounts.reserveCapacity(totalCount)

        for index in 0..<maxCount {
            for group in accountGroups where index < group.count {
                accounts.append(group[index])
            }
        }

        return accounts
    }

    private static func previewAccountIndexRange(page: Int) -> Range<Int>? {
        guard page >= 0 else { return nil }

        let startResult = page.multipliedReportingOverflow(by: previewAccountsPageSize)
        guard !startResult.overflow else { return nil }

        let endResult = startResult.partialValue.addingReportingOverflow(previewAccountsPageSize)
        guard !endResult.overflow else { return nil }

        let end = endResult.partialValue
        guard UInt32(exactly: end - 1) != nil else { return nil }

        return startResult.partialValue..<end
    }

    private static func previewSolanaAccounts(hdWallet: WalletHDWallet, page: Int) throws -> [WalletAccount] {
        guard let range = Self.previewAccountIndexRange(page: page) else { throw WalletsManager.Error.failedToDeriveAccount }
        guard let accounts = hdWallet.solanaPreviewAccounts(accountRange: range) else { throw WalletsManager.Error.failedToDeriveAccount }
        return accounts
    }

}

private extension WalletSnapshot {
    func matchesDisplayedWallet(_ other: Self) -> Bool {
        encryptedMaterialDigest != nil && hasSameAccountSource(as: other) && accounts == other.accounts
    }

    func validateExportSource(_ current: WalletContainer, account: WalletAccount?) throws {
        guard let encryptedMaterialDigest, current.id == id, current.isMnemonic == isMnemonic,
              current.encryptedMaterialDigest == encryptedMaterialDigest else {
            throw WalletsManager.Error.keychainAccessFailure
        }
        if let account {
            guard hasAccountMatching(account), current.hasAccountMatching(account) else { throw WalletKeyStoreError.accountNotFound }
        } else if current.accounts != accounts {
            throw WalletsManager.Error.keychainAccessFailure
        }
    }

    @discardableResult
    func validateAccountSource(_ current: Self) throws -> Data {
        guard let encryptedMaterialDigest else { throw WalletsManager.Error.invalidInput }
        guard hasSameAccountSource(as: current) else { throw WalletsManager.Error.accountSourceChanged }
        return encryptedMaterialDigest
    }
}

extension WalletContainer {

    func hasAccountMatching(_ account: WalletAccount) -> Bool {
        let normalizedAddress = account.coin.normalizedAddress(account.address)
        return accounts.contains { currentAccount in
            currentAccount.coin == account.coin &&
            currentAccount.derivationPath == account.derivationPath &&
            account.coin.normalizedAddress(currentAccount.address) == normalizedAddress
        }
    }

}

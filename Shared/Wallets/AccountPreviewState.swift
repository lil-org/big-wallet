import WalletDomain
import WalletAuthority
import WalletNetworking
import Foundation
import Observation

protocol AccountPreviewSession: Sendable {
    var status: WalletPreviewSession.Status { get }
    func previewAccounts(page: Int) async throws -> [WalletAccount]
    func invalidate()
}

extension WalletPreviewSession: AccountPreviewSession {}

private extension AccountPreviewSession {
    func loadAccounts(page: Int) async throws -> [WalletAccount] {
        do {
            let accounts = try await previewAccounts(page: page)
            guard status == .active else { throw CancellationError() }
            return accounts
        } catch {
            if status == .invalidated { throw WalletsManager.Error.accountSourceChanged }
            throw error
        }
    }
}

@MainActor @Observable
final class AccountPreviewState {
    struct Timing: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant
        var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

        static let live = Timing(
            now: { .now },
            sleepUntil: { try await ContinuousClock().sleep(until: $0) }
        )
    }

    private static let minimumPreviewInterval = Duration.milliseconds(230)

    enum Change: Equatable {
        case reload
        case initialPage
        case append(Range<Int>)
        case selection
        case status
        case close
        case saveFailed
    }

    enum Status: Equatable {
        case idle, loadingInitial, ready, loadingMore, recovering
        case failed(page: Int)
    }

    enum LoadPresentation: Equatable {
        case hidden, loading, failed
    }

    private enum Action: Equatable {
        case saving, reloadingStore
    }

    private(set) var wallet: WalletSnapshot
    private(set) var accounts = [WalletAccount]()
    private(set) var status = Status.idle
    private var selectedKeys: Set<WalletPreviewAccountKey>
    private let makeSession: @Sendable (WalletSnapshot) async throws -> any AccountPreviewSession
    private let timing: Timing
    private let waitForLayout: @MainActor () async -> Void
    private let didChange: (Change) -> Void
    private var session: (any AccountPreviewSession)?
    @ObservationIgnored private var preparingSession: (generation: UInt64, session: any AccountPreviewSession)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pagingTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var suspendedCreation: UInt64?
    @ObservationIgnored private var nextPage = 0
    @ObservationIgnored private var lastCompletedPageAt: ContinuousClock.Instant?
    @ObservationIgnored private var hasLoadedAllPages = false
    @ObservationIgnored private var recoveryTargetPage = 0
    @ObservationIgnored private var needsStoreRecovery = false
    private var storeLoadState = WalletsManager.LoadState.ready
    private var storeReady = true
    private var isActive = true
    private var action: Action?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    @ObservationIgnored private var actionGeneration: UInt64 = 0

    init(
        wallet: WalletSnapshot,
        makeSession: @escaping @Sendable (WalletSnapshot) async throws -> any AccountPreviewSession,
        timing: Timing = .live,
        waitForLayout: @escaping @MainActor () async -> Void = { await Task.yield() },
        didChange: @escaping (Change) -> Void
    ) {
        self.wallet = wallet
        selectedKeys = Set(wallet.accounts.map(\.previewAccountKey))
        self.makeSession = makeSession
        self.timing = timing
        self.waitForLayout = waitForLayout
        self.didChange = didChange
    }

    isolated deinit {
        loadTask?.cancel()
        pagingTask?.cancel()
        session?.invalidate()
        preparingSession?.session.invalidate()
        actionTask?.cancel()
    }

    var hasChanges: Bool {
        selectedKeys != Set(wallet.accounts.map(\.previewAccountKey))
    }

    var hasEnabledAccounts: Bool {
        !selectedKeys.isEmpty
    }

    var canEdit: Bool {
        isActive && storeReady && !isSaving && session?.status == .active && (status == .ready || status == .loadingMore)
    }

    var canRetry: Bool {
        isActive && action == nil && loadPresentation == .failed
    }

    var canSave: Bool {
        canEdit && action == nil && hasEnabledAccounts
    }

    var isSaving: Bool { action == .saving }

    var loadPresentation: LoadPresentation {
        guard isActive else { return .hidden }
        if case .failed = storeLoadState { return .failed }
        if !storeReady { return .loading }
        if hasPreviewFailure { return .failed }
        return status == .loadingInitial || status == .recovering ? .loading : .hidden
    }

    private var hasPreviewFailure: Bool {
        if case .failed = status { return true }
        return false
    }

    var enabledAccounts: [WalletAccount] {
        let loadedKeys = Set(accounts.map(\.previewAccountKey))
        return accounts.filter(isEnabled) + wallet.accounts.filter {
            isEnabled($0) && !loadedKeys.contains($0.previewAccountKey)
        }
    }

    func isEnabled(_ account: WalletAccount) -> Bool {
        selectedKeys.contains(account.previewAccountKey)
    }

    func toggle(at index: Int) {
        guard canEdit, accounts.indices.contains(index) else { return }
        let key = accounts[index].previewAccountKey
        if !selectedKeys.insert(key).inserted {
            selectedKeys.remove(key)
        }
        didChange(.selection)
    }

    func reset() {
        isActive = true
        selectedKeys = Set(wallet.accounts.map(\.previewAccountKey))
        restartInitialPreview()
    }

    private func restartInitialPreview() {
        clearPreview()
        accounts.removeAll()
        status = .loadingInitial
        startFreshSession(through: 0, change: .reload)
    }

    @discardableResult
    func retry(reloadingStore reload: @escaping @MainActor () async -> Void) -> Bool {
        guard canRetry else { return false }
        if storeReady {
            guard case .failed(let page) = status else { return false }
            startRecovery(through: page, change: .status)
            return true
        }
        let generation = beginAction(.reloadingStore)
        guard ownsAction(generation) else { return false }
        actionTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await reload()
            guard !Task.isCancelled, let self, ownsAction(generation) else { return }
            actionTask = nil
            action = nil
            didChange(.status)
        }
        return true
    }

    @discardableResult
    func save(using update: @escaping @MainActor (WalletSnapshot, [WalletAccount]) async throws -> Void) -> Bool {
        guard canSave else { return false }
        guard hasChanges else {
            finishEditing()
            return true
        }
        let wallet = wallet
        let accounts = enabledAccounts
        let generation = beginAction(.saving)
        guard ownsAction(generation) else { return false }
        actionTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await update(wallet, accounts)
                guard !Task.isCancelled, let self, ownsAction(generation) else { return }
                actionTask = nil
                action = nil
                finishEditing()
            } catch {
                guard !Task.isCancelled, let self, ownsAction(generation) else { return }
                actionTask = nil
                action = nil
                if case WalletsManager.Error.accountSourceChanged = error {
                    finishEditing()
                    return
                }
                if let session, session.status != .active {
                    suspendForStore()
                    guard isActive else { return }
                }
                didChange(.saveFailed)
            }
        }
        return true
    }

    func cancelSave() {
        guard isSaving else { return }
        cancelAction()
        didChange(.status)
    }

    private func beginAction(_ action: Action) -> UInt64 {
        actionGeneration &+= 1
        let generation = actionGeneration
        self.action = action
        didChange(.status)
        return generation
    }

    private func ownsAction(_ generation: UInt64) -> Bool {
        isActive && actionGeneration == generation && action != nil
    }

    private func cancelAction() {
        actionGeneration &+= 1
        let task = actionTask
        actionTask = nil
        action = nil
        task?.cancel()
    }

    private func finishEditing() {
        invalidate()
        didChange(.close)
    }

    private func startRecovery(through page: Int, change: Change) {
        cancelWork()
        status = .recovering
        startFreshSession(through: page, change: change)
    }

    private static func addressesAgree(_ groups: [WalletAccount]...) -> Bool {
        var addresses = [WalletPreviewAccountKey: String]()
        for account in groups.joined() {
            let address = account.normalizedPreviewAddress
            if let previous = addresses.updateValue(address, forKey: account.previewAccountKey), previous != address {
                return false
            }
        }
        return true
    }

    func suspendForStore(change: Change = .status) {
        guard status != .idle else { didChange(change); return }
        if loadTask != nil, session == nil, preparingSession == nil {
            suspendedCreation = generation
        }
        let page: Int
        if case .failed(let failedPage) = status { page = failedPage }
        else if status == .recovering { page = recoveryTargetPage }
        else { page = status == .loadingMore ? nextPage : max(nextPage - 1, 0) }
        cancelWork()
        status = .failed(page: page)
        didChange(change)
    }

    private func startFreshSession(through lastPage: Int, change: Change) {
        suspendedCreation = nil
        recoveryTargetPage = lastPage
        let wallet = wallet
        let makeSession = makeSession
        let generation = generation
        didChange(change)
        guard self.generation == generation else { return }
        loadTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let session = try await makeSession(wallet)
                var adopted = false
                defer {
                    if !adopted {
                        session.invalidate()
                        if self?.preparingSession?.generation == generation {
                            self?.preparingSession = nil
                        }
                    }
                }
                try Task.checkCancellation()
                guard self?.generation == generation else { return }
                self?.preparingSession = (generation, session)
                var accounts = [WalletAccount]()
                var completedPages = 0
                var reachedEnd = false
                for page in 0...lastPage {
                    let pageAccounts = try await session.loadAccounts(page: page)
                    try Task.checkCancellation()
                    guard self?.generation == generation else { return }
                    completedPages = page + 1
                    accounts.append(contentsOf: pageAccounts)
                    if pageAccounts.isEmpty {
                        reachedEnd = true
                        break
                    }
                }
                try Task.checkCancellation()
                guard let self, self.generation == generation else { return }
                loadTask = nil
                let sourceStatus = session.status
                if sourceStatus == .unavailable { throw CancellationError() }
                guard sourceStatus == .active, Self.addressesAgree(self.wallet.accounts, self.accounts, accounts) else {
                    finishEditing()
                    return
                }
                let recoveredKeys = Set(accounts.map(\.previewAccountKey))
                guard self.accounts.allSatisfy({ recoveredKeys.contains($0.previewAccountKey) }) else {
                    throw WalletsManager.Error.failedToDeriveAccount
                }
                self.session = session
                preparingSession = nil
                adopted = true
                self.accounts = accounts
                nextPage = completedPages
                hasLoadedAllPages = reachedEnd
                lastCompletedPageAt = timing.now()
                status = .ready
                didChange(.initialPage)
            } catch {
                guard let self, isActive else { return }
                if case WalletsManager.Error.accountSourceChanged = error,
                   self.generation == generation || suspendedCreation == generation {
                    finishEditing()
                    return
                }
                guard !Task.isCancelled, self.generation == generation else { return }
                loadTask = nil
                status = .failed(page: lastPage)
                didChange(.status)
            }
        }
    }

    func requestPaging(afterLayout needsMoreAccounts: @escaping @MainActor () -> Bool) {
        guard isActive, storeReady, pagingTask == nil, loadTask == nil, session != nil,
              !hasLoadedAllPages, status == .ready else { return }
        let generation = generation
        let waitForLayout = waitForLayout
        pagingTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await waitForLayout()
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            let needsMore = needsMoreAccounts()
            guard !Task.isCancelled, self.generation == generation else { return }
            pagingTask = nil
            if needsMore { loadMore() }
        }
    }

    private func loadMore() {
        guard isActive, storeReady, let session, loadTask == nil, !hasLoadedAllPages, status == .ready else { return }
        let generation = generation
        let page = nextPage
        let deadline = lastCompletedPageAt.map { $0 + Self.minimumPreviewInterval }
        let timing = timing
        status = .loadingMore
        didChange(.status)
        guard self.generation == generation else { return }
        loadTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                if let deadline, timing.now() < deadline { try await timing.sleepUntil(deadline) }
                try Task.checkCancellation()
                let accounts = try await session.loadAccounts(page: page)
                try Task.checkCancellation()
                guard let self, self.generation == generation else { return }
                loadTask = nil
                guard Self.addressesAgree(self.wallet.accounts, accounts) else {
                    finishEditing()
                    return
                }
                nextPage = page + 1
                lastCompletedPageAt = timing.now()
                hasLoadedAllPages = accounts.isEmpty
                status = .ready
                guard !accounts.isEmpty else { didChange(.status); return }
                let previousCount = self.accounts.count
                self.accounts.append(contentsOf: accounts)
                didChange(.append(previousCount..<self.accounts.count))
            } catch {
                guard !Task.isCancelled, let self, self.generation == generation else { return }
                loadTask = nil
                if case WalletsManager.Error.accountSourceChanged = error {
                    finishEditing()
                    return
                }
                self.session?.invalidate()
                self.session = nil
                status = .failed(page: page)
                didChange(.status)
            }
        }
    }

    func reconcileStore(loadState: WalletsManager.LoadState, isReady: Bool, wallet: WalletSnapshot?) {
        guard isActive else { return }
        let sourceStatus = session?.status ?? preparingSession?.session.status
        if sourceStatus == .invalidated {
            finishEditing()
            return
        }
        storeLoadState = loadState
        storeReady = isReady
        switch loadState {
        case .ready where isReady:
            let recoveringStore = needsStoreRecovery
            needsStoreRecovery = false
            refresh(wallet: wallet, recoveringStore: recoveringStore, sourceUnavailable: sourceStatus == .unavailable)
        case .failed:
            needsStoreRecovery = true
            suspendForStore()
        case .loading where status == .loadingInitial || status == .recovering:
            needsStoreRecovery = true
            suspendForStore()
        case .idle, .loading, .ready:
            didChange(.status)
        }
    }

    private func refresh(wallet: WalletSnapshot?, recoveringStore: Bool, sourceUnavailable: Bool) {
        guard let wallet, wallet.hasSameAccountSource(as: self.wallet),
              Self.addressesAgree(self.wallet.accounts, wallet.accounts, accounts) else {
            finishEditing()
            return
        }
        let unchanged = wallet.accounts == self.wallet.accounts
        let previousKeys = Set(self.wallet.accounts.map(\.previewAccountKey))
        let currentKeys = Set(wallet.accounts.map(\.previewAccountKey))
        let addedKeys = selectedKeys.subtracting(previousKeys)
        let removedKeys = previousKeys.subtracting(selectedKeys)
        selectedKeys = currentKeys.subtracting(removedKeys).union(addedKeys)
        self.wallet = wallet
        if sourceUnavailable {
            suspendForStore(change: .reload)
        } else if recoveringStore, case .failed(let page) = status {
            startRecovery(through: page, change: .reload)
        } else if session != nil || hasPreviewFailure || status == .recovering || status == .loadingInitial && unchanged {
            didChange(.reload)
        } else {
            restartInitialPreview()
        }
    }

    func invalidate() {
        isActive = false
        cancelAction()
        clearPreview()
    }

    private func clearPreview() {
        cancelWork()
        needsStoreRecovery = false
        status = .idle
        nextPage = 0
        lastCompletedPageAt = nil
        hasLoadedAllPages = false
    }

    private func cancelWork() {
        generation &+= 1
        let task = loadTask
        let paging = pagingTask
        let currentSession = session
        let initialSession = preparingSession?.session
        loadTask = nil
        pagingTask = nil
        session = nil
        preparingSession = nil
        currentSession?.invalidate()
        initialSession?.invalidate()
        task?.cancel()
        paging?.cancel()
    }
}

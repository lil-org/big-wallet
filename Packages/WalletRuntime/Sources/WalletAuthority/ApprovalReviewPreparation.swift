import WalletDomain

@MainActor
struct ApprovalReviewPreparation {
    enum CatalogSource {
        case published(reload: @MainActor () async -> Bool, current: @MainActor () -> WalletReviewCatalog?)
        case vault(read: @MainActor () async -> WalletReviewCatalog?)
    }

    enum Failure: Error {
        case changed, retry, unavailable
    }

    typealias Output = (snapshot: ExtensionBridge.Snapshot, result: DappRequestPreparationResult)

    let load: @MainActor () async -> ExtensionBridge.SnapshotResult
    let isCurrent: @MainActor () -> Bool
    let checkOwnership: @MainActor (ExtensionBridge.Snapshot) -> Failure?

    func currentRequest(matching binding: ExtensionBridge.RequestBinding? = nil) async throws(Failure) -> ExtensionBridge.Snapshot {
        guard isCurrent() else { throw .unavailable }
        let loaded = await load()
        guard isCurrent() else { throw .unavailable }
        switch loaded {
        case .missing: throw .changed
        case .unavailable: throw .retry
        case .found(let snapshot):
            if let failure = checkOwnership(snapshot) { throw failure }
            if let binding, snapshot.requestBinding != binding { throw .changed }
            guard isCurrent() else { throw .unavailable }
            return snapshot
        }
    }

    func prepare(
        _ binding: ExtensionBridge.RequestBinding,
        using prepare: @MainActor (ExtensionBridge.RequestBinding, WalletReviewCatalog?) async -> DappRequestPreparation,
        catalog: CatalogSource
    ) async throws(Failure) -> Output {
        let initial = await prepare(binding, nil)
        guard isCurrent() else { throw .unavailable }
        if case .needsCatalog = initial, case .published(let reload, _) = catalog {
            guard await reload() else { throw .retry }
            _ = try await currentRequest(matching: binding)
        }
        let result = await initial.resolvingCatalog {
            switch catalog {
            case .published(_, let current): current()
            case .vault(let read): await binding.availableReviewCatalog(read)
            }
        }
        guard isCurrent() else { throw .unavailable }
        guard case .prepared(_, let reviewed?) = result else {
            if case .catalogUnavailable = result, case .published = catalog { throw .retry }
            return (try await currentRequest(matching: binding), result)
        }

        switch catalog {
        case .published(_, let current):
            let snapshot = try await currentRequest(matching: binding)
            guard current() == reviewed else { throw .retry }
            return (snapshot, result)
        case .vault(let read):
            let latest = await read()
            let snapshot = try await currentRequest(matching: binding)
            guard let latest else { return (snapshot, .catalogUnavailable) }
            guard latest.hasSameReviewAccounts(as: reviewed) else { return (snapshot, .prepared(.unavailable, catalog: nil)) }
            return (snapshot, result)
        }
    }
}

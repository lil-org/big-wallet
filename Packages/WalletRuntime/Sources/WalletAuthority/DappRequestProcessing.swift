import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

@MainActor
protocol DappRequestProcessing {
    func prepare(
        _ binding: ExtensionBridge.RequestBinding,
        catalog: WalletReviewCatalog?
    ) async -> DappRequestPreparation

    func execute(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        signer: (any WalletSigning)?
    ) async -> ApprovedExecutionResult
}

enum DappRequestPreparationResult: Sendable {
    case catalogUnavailable
    case prepared(DappRequestPreparation, catalog: WalletReviewCatalog?)
}

extension DappRequestProcessing {
    func prepare(
        _ binding: ExtensionBridge.RequestBinding,
        loadingCatalog: () async -> WalletReviewCatalog?
    ) async -> DappRequestPreparationResult {
        let initial = await prepare(binding, catalog: nil)
        return await initial.resolvingCatalog { await binding.availableReviewCatalog(loadingCatalog) }
    }
}

extension ExtensionBridge.RequestBinding {
    @MainActor
    func availableReviewCatalog(_ read: () async -> WalletReviewCatalog?) async -> WalletReviewCatalog? {
        guard let catalog = await read(), !Task.isCancelled else { return nil }
        if let account = request.authorizedAccount, catalog.availability(of: account) == .unavailable { return nil }
        return catalog
    }
}

extension DappRequestPreparation {
    @MainActor
    func resolvingCatalog(
        loadingCatalog: () async -> WalletReviewCatalog?
    ) async -> DappRequestPreparationResult {
        guard !Task.isCancelled else { return .prepared(.unavailable, catalog: nil) }
        guard case .needsCatalog(let resolve) = self else {
            return .prepared(self, catalog: nil)
        }
        guard let catalog = await loadingCatalog() else {
            return Task.isCancelled ? .prepared(.unavailable, catalog: nil) : .catalogUnavailable
        }
        guard !Task.isCancelled else { return .prepared(.unavailable, catalog: nil) }
        let preparation = await resolve(catalog)
        guard !Task.isCancelled else { return .prepared(.unavailable, catalog: nil) }
        return .prepared(preparation, catalog: catalog)
    }
}

import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

@MainActor
final class NativeApprovalFinalizer {
    typealias SigningPreparationFactory = @MainActor @Sendable (WalletSigningScope) -> WalletSigningPreparation

    private let store: NativeApprovalStore
    private let refreshWalletCatalog: @MainActor () async -> WalletReviewCatalog?
    private let makeSigningPreparation: SigningPreparationFactory
    private let networkResolver: @MainActor (Int) async -> ApprovalNetworkResolution
    private let customDefinitionResult: @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult
    private let executor: DurableApprovalExecutor

    init(
        store: NativeApprovalStore,
        executionEnvironment: DurableApprovalExecutor.Environment,
        refreshWalletCatalog: @escaping @MainActor () async -> WalletReviewCatalog?,
        makeSigningPreparation: @escaping SigningPreparationFactory,
        networkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution,
        customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult
    ) {
        self.store = store
        self.refreshWalletCatalog = refreshWalletCatalog
        self.makeSigningPreparation = makeSigningPreparation
        self.networkResolver = networkResolver
        self.customDefinitionResult = customDefinitionResult
        executor = DurableApprovalExecutor(
            store: store,
            environment: executionEnvironment
        )
    }

    func attempt(consent: ReviewConsent) async -> NativeApprovalOperation.Result {
        let claim: ExtensionBridge.ApprovalClaim
        switch await store.claimNativeExecution(consent: consent) {
        case .claimed(let value):
            claim = value
        case .executing:
            return .pending
        case .reviewRequired:
            return .reviewRequired
        case .responded, .missing:
            consent.invalidateAuthorization()
            return .responseReady
        case .ownershipLost, .unavailable:
            consent.invalidateAuthorization()
            return .interruptionRequired
        }
        defer { consent.invalidateAuthorization() }
        let outcome = await executor.execute(
            claim: claim,
            prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                let preparation = consent.intent.action.signingAccount.map { account in
                    self.makeSigningPreparation(WalletSigningScope(
                        handle: claim.handle, approvedAccount: account,
                        signingDeadline: claim.authority.signingDeadline(for: claim.request)
                    ))
                }
                return .ready(consent: consent, signing: preparation)
            },
            resolve: resolve
        )
        switch outcome {
        case .finished(.persisted):
            return .responseReady
        case .finished(.nonceConflict):
            return .nonceConflict
        case .finished(.preflightExpired):
            return .preflightExpired
        case .finished(.reviewRequired):
            return .reviewRequired
        case .finished(.ownershipLost), .finished(.retryablePersistenceFailure), .finished(.abandoned):
            return .interruptionRequired
        case .preparationStopped(let reason, _):
            switch reason {}
        }
    }

    private func resolve(_ consent: ReviewConsent) async -> DurableApprovalExecutor.Resolution {
        await DappApprovalResolver.resolve(
            consent,
            refreshWalletCatalog: refreshWalletCatalog,
            networkResolver: networkResolver,
            customDefinitionResult: customDefinitionResult
        )
    }
}


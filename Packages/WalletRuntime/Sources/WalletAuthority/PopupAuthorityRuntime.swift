import Foundation
import WalletDomain

@MainActor
public final class PopupAuthorityRuntime {
    struct Dependencies {
        var makeVault: @MainActor (AuthorityRuntimeConfiguration, AuthorityComposition.Dependencies) -> SafariApprovalVault = {
            SafariApprovalVault(fileURL: $0.storage.containerURL?.appendingPathComponent("SafariApprovalVault.v1"),
                clock: $1.clock, hooks: $1.hooks)
        }
        var makeMetadata: @MainActor () -> WalletsMetadataService = { .live(readOnly: true) }
    }

    public let requests: ExtensionBridge
    public let admission: DappRequestAdmission
    public let networks: NetworkResolver
    public let messages: AuthorityMessages
    private let vault: SafariApprovalVault
    private let metadata: WalletsMetadataService
    private let executionEnvironment: DurableApprovalExecutor.Environment
    private let preparation: TransactionApprovalOperations
    private let approvalNetworkResolver: @MainActor (Int) async -> ApprovalNetworkResolution
    private let loadNetworkCatalog: @MainActor @Sendable () async -> PopupNetworkCatalog?
    private let definitionResult: @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult
    private nonisolated let invalidateCache: @Sendable () -> Void

    public static func live(configuration: AuthorityRuntimeConfiguration,
                            solanaEndpoints: any SolanaEndpointResolving,
                            broadcaster: any SignedTransactionBroadcasting,
                            preparation: TransactionApprovalOperations) -> PopupAuthorityRuntime {
        PopupAuthorityRuntime(composition: .init(configuration: configuration), solanaEndpoints: solanaEndpoints,
            broadcaster: broadcaster, preparation: preparation, dependencies: .init())
    }

    init(composition: AuthorityComposition, solanaEndpoints: any SolanaEndpointResolving,
         broadcaster: any SignedTransactionBroadcasting, preparation: TransactionApprovalOperations,
         dependencies: Dependencies) {
        requests = composition.requests
        networks = composition.networks
        messages = composition.configuration.messages
        approvalNetworkResolver = composition.resolveApprovalNetwork
        loadNetworkCatalog = composition.loadPopupNetworkCatalog
        definitionResult = composition.compareCustomNetwork
        invalidateCache = composition.dependencies.invalidateCache
        self.preparation = preparation
        let metadata = dependencies.makeMetadata()
        self.metadata = metadata
        let vault = dependencies.makeVault(composition.configuration, composition.dependencies)
        self.vault = vault
        composition.accountAvailability.bind(WalletAccountAvailability.vault(vault))
        let processor = composition.makeRequestProcessor(solanaEndpoints: solanaEndpoints)
        executionEnvironment = .init(requestProcessor: processor, broadcaster: broadcaster,
            hooks: composition.dependencies.hooks, clock: composition.dependencies.clock, monotonicClock: composition.dependencies.monotonicClock)
        admission = DappRequestAdmission(store: composition.requests, requestProcessor: processor,
            reviewCatalog: { await awaitBackgroundOperation { vault.reviewCatalog() } ?? nil })
    }

    public func accountName(walletID: String, account: WalletAccount) -> String? {
        metadata.getAccountName(walletId: walletID, account: account)
    }

    public func makePopupApprovalAuthority(
        approvalSubjectTitle: @escaping @MainActor @Sendable (ApprovalSubject) -> String,
        loadTransactionContext: @escaping @MainActor @Sendable (SendTransactionAction) async -> String?
    ) -> PopupApprovalAuthority {
        PopupApprovalAuthority(store: requests,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { [vault] in await awaitBackgroundOperation { vault.reviewCatalog() } ?? nil },
                approvalCatalog: { [vault] in await awaitBackgroundOperation { vault.approvalCatalog() } ?? nil },
                unlockWallets: { [vault, messages] in
                    await vault.unlockResult(reason: $0, cancelTitle: messages[.cancel], scope: $1)
                },
                refreshAccountNames: { [metadata] in await metadata.refreshIfNeeded().value }),
            loadsTransactionContext: true, transactionApprovalOperations: preparation,
            invalidateNetworkCache: invalidateCache,
            loadNetworkCatalog: loadNetworkCatalog,
            approvalNetworkResolver: approvalNetworkResolver,
            executionEnvironment: executionEnvironment, approvalSubjectTitle: approvalSubjectTitle,
            customDefinitionResult: definitionResult, messages: messages, loadTransactionContext: loadTransactionContext)
    }

    nonisolated public func invalidateNetworkCache() { invalidateCache() }
}

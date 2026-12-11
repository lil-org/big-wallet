import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

@concurrent
func awaitBackgroundOperation<Value: Sendable>(
    _ operation: @escaping @Sendable () -> Value
) async -> Value? {
    guard !Task.isCancelled else { return nil }
    let value = operation()
    return Task.isCancelled ? nil : value
}

struct BoundApprovalIntent: Sendable {
    let binding: ExtensionBridge.RequestBinding
    let action: DappRequestAction

    fileprivate init(binding: ExtensionBridge.RequestBinding, action: DappRequestAction) {
        self.binding = binding
        self.action = action
    }

    func rebinding(to fresh: ExtensionBridge.RequestBinding, expectedReplacementNonce: ReplacementNonce?) -> Self? {
        guard binding.matchesRequestAndAuthority(fresh), fresh.replacementNonce == expectedReplacementNonce else { return nil }
        return Self(binding: fresh, action: action)
    }
}

struct DappRequestProcessor: DappRequestProcessing {

    private let ethereumNetworkResolver: @Sendable (Int) async -> ApprovalNetworkResolution
    private let selectionNetworkResolver: @Sendable (String?) -> EthereumNetwork?
    private let customDefinitionResult: @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult
    private let ethereumSigningContent: @Sendable (SafariRequest.Ethereum) -> SigningReviewContent?
    private let ethereumTransactionParsing: @Sendable (SafariRequest.Ethereum) -> Result<Transaction, TransactionParsingError>
    private let solana: SolanaSigner
    private let solanaEndpoints: any SolanaEndpointResolving
    private let solanaSummaryLabels: SolanaTransactionSummaryFormatter.Labels

    nonisolated init(
        ethereumNetworkResolver: @escaping @Sendable (Int) async -> ApprovalNetworkResolution,
        selectionNetworkResolver: @escaping @Sendable (String?) -> EthereumNetwork?,
        customDefinitionResult: @escaping @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult,
        solanaEndpoints: any SolanaEndpointResolving,
        solanaSummaryLabels: SolanaTransactionSummaryFormatter.Labels,
        solana: SolanaSigner = SolanaSigner(),
        ethereumSigningContent: @escaping @Sendable (SafariRequest.Ethereum) -> SigningReviewContent? = {
            EthereumDappRequestProcessor.signingReviewContent(for: $0)
        },
        ethereumTransactionParsing: @escaping @Sendable (SafariRequest.Ethereum) -> Result<Transaction, TransactionParsingError> = {
            $0.transactionParsingResult
        }
    ) {
        self.ethereumNetworkResolver = ethereumNetworkResolver
        self.selectionNetworkResolver = selectionNetworkResolver
        self.customDefinitionResult = customDefinitionResult
        self.ethereumSigningContent = ethereumSigningContent
        self.ethereumTransactionParsing = ethereumTransactionParsing
        self.solana = solana
        self.solanaEndpoints = solanaEndpoints
        self.solanaSummaryLabels = solanaSummaryLabels
    }

    @concurrent nonisolated func prepare(
        _ binding: ExtensionBridge.RequestBinding,
        catalog: WalletReviewCatalog?
    ) async -> DappRequestPreparation {
        guard !Task.isCancelled else { return .unavailable }
        let signingContent: SigningReviewContent?
        if case .ethereum(let body) = binding.request.body,
           body.method == .signTypedMessage || body.method == .signPersonalMessage {
            signingContent = ethereumSigningContent(body)
        } else {
            signingContent = nil
        }
        let transactionParsingResult: Result<Transaction, TransactionParsingError>?
        if case .ethereum(let body) = binding.request.body, body.method == .signTransaction {
            transactionParsingResult = ethereumTransactionParsing(body)
        } else {
            transactionParsingResult = nil
        }
        let network = initialSelectionNetwork(for: binding.request)
        return await resumePreparation(binding, catalog: catalog, ethereumSigningContent: signingContent,
            ethereumTransactionParsingResult: transactionParsingResult, selectionNetwork: network)
    }

    nonisolated func initialSelectionNetwork(for request: SafariRequest) -> EthereumNetwork? {
        guard request.authorizedAccount == nil, let context = request.accountSelectionContext else { return nil }
        return selectionNetworkResolver(context.ethereumChainId)
    }

    nonisolated func resolvePreparation(
        _ binding: ExtensionBridge.RequestBinding,
        catalog: WalletReviewCatalog?,
        ethereumSigningContent: SigningReviewContent?,
        ethereumTransactionParsingResult: Result<Transaction, TransactionParsingError>?,
        selectionNetwork: EthereumNetwork?,
        ethereumNetworkResolver: (Int) -> ApprovalNetworkResolution
    ) -> DappRequestPreparation {
        guard !Task.isCancelled else { return .unavailable }
        let request = binding.request
        let preparation: UnboundDappRequestPreparation
        switch request.body {
        case .ethereum(let body):
            preparation = EthereumDappRequestProcessor.prepare(
                request: request,
                body: body,
                signingContent: ethereumSigningContent,
                transactionParsingResult: ethereumTransactionParsingResult,
                catalog: catalog,
                selectionNetwork: selectionNetwork,
                networkResolver: ethereumNetworkResolver,
                customDefinitionResult: customDefinitionResult
            )
        case .solana(let body):
            preparation = SolanaDappRequestProcessor.prepare(
                request: request,
                body: body,
                catalog: catalog,
                solana: solana,
                endpoints: solanaEndpoints, labels: solanaSummaryLabels
            )
        case .unknown:
            guard let context = request.accountSelectionContext else { return .unavailable }
            if let catalog {
                preparation = Self.prepareSwitchAccount(
                    context: context,
                    catalog: catalog,
                    network: selectionNetwork
                )
            } else {
                preparation = .needsCatalog
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        switch preparation {
        case .needsCatalog:
            return .needsCatalog { catalog in
                await resumePreparation(binding, catalog: catalog, ethereumSigningContent: ethereumSigningContent,
                    ethereumTransactionParsingResult: ethereumTransactionParsingResult, selectionNetwork: selectionNetwork)
            }
        case .unavailable:
            return .unavailable
        case .immediate(let resolution):
            return .immediate(resolution)
        case .approval(let action):
            if let replacement = binding.replacementNonce {
                guard let restored = replacement.restoring(to: action, authorizedAccount: request.authorizedAccount, catalog: catalog) else {
                    return .immediate(.failure(.init(messageKey: .providerNotReady, code: 4100)))
                }
                return .approval(BoundApprovalIntent(binding: binding, action: restored))
            }
            return .approval(BoundApprovalIntent(binding: binding, action: action))
        }
    }

    @concurrent nonisolated private func resumePreparation(
        _ binding: ExtensionBridge.RequestBinding,
        catalog: WalletReviewCatalog?,
        ethereumSigningContent: SigningReviewContent?,
        ethereumTransactionParsingResult: Result<Transaction, TransactionParsingError>?,
        selectionNetwork: EthereumNetwork?
    ) async -> DappRequestPreparation {
        guard !Task.isCancelled else { return .unavailable }
        let resolvedNetwork: (chainID: Int, resolution: ApprovalNetworkResolution)?
        if case .ethereum(let body) = binding.request.body,
           let chainID = EthereumDappRequestProcessor.preparationChainID(for: body, transactionParsingResult: ethereumTransactionParsingResult) {
            resolvedNetwork = (chainID, await ethereumNetworkResolver(chainID))
        } else {
            resolvedNetwork = nil
        }
        guard !Task.isCancelled else { return .unavailable }
        return resolvePreparation(binding, catalog: catalog, ethereumSigningContent: ethereumSigningContent,
            ethereumTransactionParsingResult: ethereumTransactionParsingResult,
            selectionNetwork: selectionNetwork, ethereumNetworkResolver: { chainID in
                guard let resolvedNetwork, resolvedNetwork.chainID == chainID else { return .unavailable }
                return resolvedNetwork.resolution
            })
    }

    func execute(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        signer: (any WalletSigning)?
    ) async -> ApprovedExecutionResult {
        guard permit.consumeExecution() else { return .rollback }
        switch permit.approval.kind {
        case .accountSelection:
            return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
        case .signing(_, let payload):
            guard permit.isExecuting,
                  payload.coin.correspondingInpageProvider == permit.request.provider,
                  let signer else { return .rollback }
            switch await signer.sign() {
            case .success(let output):
                guard permit.isExecuting else { return .rollback }
                guard output.executionID == permit.executionID else {
                    return Self.approvedFailure(.internalError, permit: permit)
                }
                switch output {
                case .response(let completion):
                    return .completed(completion)
                case .broadcast(let broadcast):
                    return .broadcast(broadcast)
                }
            case .failure(.authorizationUnavailable):
                return .rollback
            case .failure(.failedToSign):
                return Self.approvedFailure(
                    .init(messageKey: .failedToSign, code: ProviderResponseError.internalErrorCode),
                    permit: permit
                )
            case .failure(.invalidTransaction):
                let error: ProviderResponseError = payload.coin == .solana
                    ? .init(messageKey: .somethingWentWrong, code: 4200)
                    : .internalError
                return Self.approvedFailure(error, permit: permit)
            }
        case .addEthereumChain:
            guard let completion = ApprovedCompletion.chainAdded(permit: permit) else {
                return Self.approvedFailure(.init(messageKey: .somethingWentWrong), permit: permit)
            }
            return .completed(completion)
        }
    }

    private static func approvedFailure(
        _ error: ProviderResponseError,
        permit: ExtensionBridge.ApprovedExecutionPermit
    ) -> ApprovedExecutionResult {
        ApprovedCompletion.failure(error, permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
    }

    nonisolated private static func prepareSwitchAccount(
        context: SafariRequest.AccountSelectionContext,
        catalog: WalletReviewCatalog,
        network: EthereumNetwork?
    ) -> UnboundDappRequestPreparation {
        let initiallyConnectedProviders = context.initiallyConnectedProviders
        let preselectedAccounts = initiallyConnectedProviders.isEmpty
            ? catalog.suggestedAccounts()
            : context.connectedAccounts.compactMap { catalog.specificAccount(descriptor: $0) }
        let action = SelectAccountAction(
            coinType: nil,
            selectedAccounts: Set(preselectedAccounts),
            initiallyConnectedProviders: initiallyConnectedProviders,
            network: network
        )
        return .approval(.switchAccount(action))
    }

    nonisolated static func accountSelectionResponse(
        request: SafariRequest,
        action: SelectAccountAction,
        selection: ResolvedDappApproval.Selection
    ) -> ResponseToExtension {
        let accounts = selection.accounts
        let network = selection.network
        let descriptors = accounts.map { WalletAccountDescriptor(walletID: $0.walletId, account: $0.account) }

        switch request.body {
        case .unknown:
            var updates = accounts.compactMap {
                selectedAccountUpdate(for: $0.account, chain: network)
            }
            guard updates.count == accounts.count else {
                return response(to: request, error: .internalError)
            }
            for provider in disconnectedProviders(
                initiallyConnectedProviders: action.initiallyConnectedProviders,
                selectedAccounts: accounts
            ) {
                switch provider {
                case .ethereum: updates.append(.disconnectEthereum)
                case .solana: updates.append(.disconnectSolana)
                case .unknown, .multiple: break
                }
            }
            return ResponseToExtension(
                for: request, payload: .result(.null), mutation: .accounts(updates),
                approvedAccounts: descriptors
            )
        case .ethereum(let body) where body.method == .requestAccounts:
            guard let network, let account = accounts.first?.account,
                  account.coin == .ethereum else {
                return response(to: request, error: .internalError)
            }
            return ResponseToExtension(
                for: request,
                payload: .result(.strings([account.address])),
                mutation: .accounts([.ethereum(address: account.address, chainId: network.chainIdHexString)]),
                approvedAccounts: descriptors
            )
        case .solana(let body) where body.method == .connect:
            guard let account = accounts.first?.account, account.coin == .solana else {
                return response(to: request, error: .internalError)
            }
            return ResponseToExtension(
                for: request,
                payload: .result(.solanaPublicKey(account.address)),
                mutation: .accounts([.solana(publicKey: account.address)]),
                approvedAccounts: descriptors
            )
        case .ethereum, .solana:
            return response(to: request, error: .internalError)
        }
    }

    nonisolated private static func selectedAccountUpdate(
        for account: WalletAccount,
        chain: EthereumNetwork?
    ) -> ResponseToExtension.AccountUpdate? {
        switch account.coin {
        case .ethereum:
            guard let chain else { return nil }
            return .ethereum(address: account.address, chainId: chain.chainIdHexString)
        case .solana:
            return .solana(publicKey: account.address)
        }
    }

    nonisolated private static func disconnectedProviders(
        initiallyConnectedProviders: Set<InpageProvider>,
        selectedAccounts: [SpecificWalletAccount]
    ) -> Set<InpageProvider> {
        let selectedCoins = Set(selectedAccounts.map { $0.account.coin })
        return initiallyConnectedProviders.filter { provider in
            guard let coin = WalletCoin.correspondingToInpageProvider(provider) else {
                return true
            }
            return !selectedCoins.contains(coin)
        }
    }

    nonisolated private static func response(
        to request: SafariRequest,
        error: ProviderResponseError
    ) -> ResponseToExtension {
        return ResponseToExtension(for: request, payload: .error(error))
    }
}


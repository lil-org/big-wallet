import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

struct EthereumDappRequestProcessor {

    enum ChainAdditionResolution {
        case approvalRequired
        case immediate(ImmediateResolution)
        case unavailable
    }

    private enum ChainSwitchValidation {
        case valid
        case failure(ProviderResponseError)
        case unavailable
    }

    static func preparationChainID(
        for body: SafariRequest.Ethereum,
        transactionParsingResult: Result<Transaction, TransactionParsingError>?
    ) -> Int? {
        switch body.method {
        case .signTransaction:
            guard case .success? = transactionParsingResult else { return nil }
            return body.currentChainId
        case .switchEthereumChain:
            return body.switchToChainId
        case .addEthereumChain:
            guard let network = EthereumNetworkFromDapp.from(body.parameters),
                  let chainID = Int(hexString: network.chainId), chainID > 0 else { return nil }
            return chainID
        case .requestAccounts, .signTypedMessage, .signPersonalMessage, .ecRecover:
            return nil
        }
    }

    static func prepare(
        request: SafariRequest,
        body: SafariRequest.Ethereum,
        signingContent: SigningReviewContent?,
        transactionParsingResult: Result<Transaction, TransactionParsingError>?,
        catalog: WalletReviewCatalog?,
        selectionNetwork: EthereumNetwork?,
        networkResolver: (Int) -> ApprovalNetworkResolution,
        customDefinitionResult: (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult
    ) -> UnboundDappRequestPreparation {
        lazy var walletAndAccount = request.authorizedAccount.flatMap { descriptor in
            guard descriptor.coin == .ethereum,
                  (body.method == .switchEthereumChain && body.address.isEmpty) ||
                    descriptor.normalizedAddress == WalletCoin.ethereum.normalizedAddress(body.address)
            else { return nil as SpecificWalletAccount? }
            return catalog?.specificAccount(descriptor: descriptor)
        }.map { ($0.walletId, $0.account) }

        switch body.method {
        case .addEthereumChain:
            return prepareAddChain(request: request, body: body, networkResolver: networkResolver,
                customDefinitionResult: customDefinitionResult)
        case .requestAccounts:
            if let account = request.authorizedAccount, account.coin == .ethereum {
                return .immediate(.existingEthereumAccounts)
            }
            guard let catalog else { return .needsCatalog }
            guard let context = request.accountSelectionContext,
                  Int(hexString: context.ethereumChainId) != nil else { return .unavailable }
            let action = SelectAccountAction(
                coinType: .ethereum,
                selectedAccounts: Set(catalog.suggestedAccounts(coin: .ethereum)),
                initiallyConnectedProviders: [],
                network: selectionNetwork
            )
            return .approval(.selectAccount(action))
        case .signTypedMessage, .signPersonalMessage:
            guard !Task.isCancelled else { return .unavailable }
            guard let content = signingContent else {
                return .immediate(immediateGenericFailure(to: request))
            }
            guard catalog != nil else { return .needsCatalog }
            guard let walletAndAccount else {
                return .immediate(immediateGenericFailure(to: request))
            }
            return .approval(.approveMessage(SignMessageAction(
                subject: content.subject,
                walletId: walletAndAccount.0,
                account: walletAndAccount.1,
                meta: content.meta,
                payload: content.payload
            )))
        case .signTransaction:
            guard let transactionParsingResult else { return .unavailable }
            let transaction: Transaction
            switch transactionParsingResult {
            case .success(let value):
                transaction = value
            case .failure(let error):
                return .immediate(immediateFailure(
                    to: request,
                    error: transactionProviderError(for: error)
                ))
            }
            guard let chainId = body.currentChainId else {
                return .immediate(immediateFailure(to: request, error: .internalError))
            }
            let resolvedNetwork: ResolvedEthereumNetwork
            switch networkResolver(chainId) {
            case .resolved(let network): resolvedNetwork = network
            case .missing, .catalogOwnedButUnavailable: return .immediate(.failure(.internalError))
            case .repairRequired:
                return .immediate(.failure(.init(messageKey: .customNetworkRepairRequired, code: ProviderResponseError.internalErrorCode)))
            case .unavailable: return .unavailable
            }
            guard resolvedNetwork.network.chainId == chainId else {
                return .immediate(.failure(.internalError))
            }
            guard catalog != nil else { return .needsCatalog }
            guard let walletAndAccount else {
                return .immediate(immediateFailure(
                    to: request,
                    error: .init(messageKey: .providerNotReady, code: 4100)
                ))
            }

            let walletId = walletAndAccount.0
            let account = walletAndAccount.1
            let action = SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: resolvedNetwork,
                walletId: walletId,
                account: account
            )
            return .approval(.approveTransaction(action))
        case .ecRecover:
            if let (signature, message) = body.signatureAndMessage,
               let recovered = EthereumSigner.recover(signature: signature, message: message) {
                return .immediate(.ethereumRecoveredAddress(recovered))
            }
            return .immediate(immediateFailure(
                to: request,
                error: .init(messageKey: .failedToVerify)
            ))
        case .switchEthereumChain:
            guard let chainId = body.switchToChainId else {
                return .immediate(immediateFailure(
                    to: request,
                    error: .init(messageKey: .unrecognizedChainId, code: 4902)
                ))
            }
            switch validateChainSwitch(request: request, body: body, chainId: chainId, network: networkResolver(chainId)) {
            case .valid: break
            case .failure(let error): return .immediate(.failure(error))
            case .unavailable: return .unavailable
            }
            if request.authorizedEthereumChainId == String.hex(chainId, withPrefix: true) {
                return .immediate(.ethereumChain(String.hex(chainId, withPrefix: true)))
            }
            if request.authorizedAccount != nil || !body.address.isEmpty {
                guard catalog != nil else { return .needsCatalog }
                guard walletAndAccount != nil else {
                    return .immediate(immediateFailure(
                        to: request,
                        error: .init(messageKey: .providerNotReady, code: 4100)
                    ))
                }
            }
            return .immediate(.ethereumChain(String.hex(chainId, withPrefix: true)))
        }
    }

    static func sameChainSwitchTarget(for request: SafariRequest) -> Int? {
        guard case .ethereum(let body) = request.body,
              body.method == .switchEthereumChain,
              let chainId = body.switchToChainId,
              request.authorizedEthereumChainId == String.hex(chainId, withPrefix: true) else { return nil }
        return chainId
    }

    static func sameChainSwitchResponse(
        for request: SafariRequest,
        network: ApprovalNetworkResolution
    ) -> ResponseToExtension? {
        guard case .ethereum(let body) = request.body,
              let chainId = sameChainSwitchTarget(for: request) else { return nil }
        switch validateChainSwitch(request: request, body: body, chainId: chainId, network: network) {
        case .valid: return ResponseToExtension(for: request, payload: .result(.null))
        case .failure(let error): return ResponseToExtension(for: request, error: error)
        case .unavailable: return nil
        }
    }

    private static func validateChainSwitch(
        request: SafariRequest,
        body: SafariRequest.Ethereum,
        chainId: Int,
        network: ApprovalNetworkResolution
    ) -> ChainSwitchValidation {
        switch network {
        case .resolved: break
        case .missing: return .failure(.init(messageKey: .unrecognizedChainId, code: 4902))
        case .catalogOwnedButUnavailable: return .failure(.internalError)
        case .repairRequired:
            return .failure(.init(messageKey: .customNetworkRepairRequired, code: ProviderResponseError.internalErrorCode))
        case .unavailable: return .unavailable
        }
        if request.authorizedEthereumChainId == String.hex(chainId, withPrefix: true), !body.address.isEmpty {
            guard let account = request.authorizedAccount, account.coin == .ethereum,
                  account.normalizedAddress == WalletCoin.ethereum.normalizedAddress(body.address) else {
                return .failure(.init(messageKey: .providerNotReady, code: 4100))
            }
        }
        return .valid
    }

    static func signingReviewContent(for body: SafariRequest.Ethereum) -> SigningReviewContent? {
        switch body.method {
        case .signTypedMessage:
            guard let raw = body.raw,
                  let prepared = PreparedEthereumTypedData(json: raw) else { return nil }
            return SigningReviewContent(
                subject: .signTypedData,
                meta: prepared.rawJSON,
                payload: .signature(.ethereumTypedData(prepared))
            )
        case .signPersonalMessage:
            guard let data = body.message else { return nil }
            return SigningReviewContent(
                subject: .signPersonalMessage,
                meta: String(data: data, encoding: .utf8) ?? WalletCrypto.hexString(data: data),
                payload: .signature(.ethereumPersonalMessage(data))
            )
        case .addEthereumChain, .requestAccounts, .signTransaction, .ecRecover, .switchEthereumChain:
            return nil
        }
    }

    static func existingChainAdditionMatches(
        approvedNetwork: EthereumNetworkFromDapp,
        resolvedNetwork: ResolvedEthereumNetwork,
        customDefinitionResult: (
            EthereumNetworkFromDapp
        ) -> CustomNetworkInsertionResult
    ) -> Bool {
        guard resolvedNetwork.source == .custom else { return true }
        let action = AddEthereumChainAction(chainToAdd: approvedNetwork)
        return action.matches(resolvedNetwork) && customDefinitionResult(action.chainToAdd) == .matching
    }

    static func transactionProviderError(
        for error: TransactionParsingError
    ) -> ProviderResponseError {
        switch error {
        case .invalidParameters:
            return .init(messageKey: .somethingWentWrong, code: -32_602)
        case .unsupportedTransactionType:
            return .init(messageKey: .somethingWentWrong, code: 4200)
        }
    }

    static func providerError(for failure: EthereumSendFailure) -> ProviderResponseError {
        switch failure {
        case .rpc(.serverError(let code, let message, let dataJSON)):
            return .init(
                message: message,
                code: code,
                context: dataJSON.map(ProviderResponseError.Context.dataJSON)
            )
        case .rpc(.unknown), .transport:
            return .init(
                messageKey: .failedToSend,
                code: ProviderResponseError.internalErrorCode
            )
        case .rpc(.notSubmitted):
            return .init(
                messageKey: .failedToSend,
                code: ProviderResponseError.internalErrorCode
            )
        }
    }

    private static func prepareAddChain(
        request: SafariRequest,
        body: SafariRequest.Ethereum,
        networkResolver: (Int) -> ApprovalNetworkResolution,
        customDefinitionResult: (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult
    ) -> UnboundDappRequestPreparation {
        guard let chainToAdd = EthereumNetworkFromDapp.from(body.parameters),
              let chainId = Int(hexString: chainToAdd.chainId),
              chainId > 0 else {
            return .immediate(immediateGenericFailure(to: request))
        }

        let network: EthereumNetworkResolution
        switch networkResolver(chainId) {
        case .resolved(let resolved): network = .resolved(resolved)
        case .missing: network = .unknown
        case .catalogOwnedButUnavailable: return .immediate(.failure(.internalError))
        case .repairRequired:
            return .immediate(.failure(.init(messageKey: .customNetworkRepairRequired, code: ProviderResponseError.internalErrorCode)))
        case .unavailable: return .unavailable
        }
        let action = AddEthereumChainAction(chainToAdd: chainToAdd)
        switch chainAdditionResolution(action, networkResolver: { _ in network },
            customDefinitionResult: customDefinitionResult) {
        case .immediate(let immediate):
            return .immediate(immediate)
        case .unavailable:
            return .unavailable
        case .approvalRequired:
            return .approval(.addEthereumChain(action))
        }
    }

    static func chainAdditionResolution(
        _ action: AddEthereumChainAction,
        networkResolver: (Int) -> EthereumNetworkResolution,
        customDefinitionResult: (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult
    ) -> ChainAdditionResolution {
        let chainToAdd = action.chainToAdd
        guard let chainId = Int(hexString: chainToAdd.chainId), chainId > 0 else {
            return .immediate(.failure(.init(messageKey: .somethingWentWrong)))
        }
        switch networkResolver(chainId) {
        case .resolved(let resolvedNetwork):
            if resolvedNetwork.source == .custom {
                guard action.matches(resolvedNetwork) else {
                    return .immediate(.failure(.init(messageKey: .somethingWentWrong)))
                }
                switch customDefinitionResult(chainToAdd) {
                case .matching: break
                case .busy, .unavailable: return .unavailable
                case .repairRequired:
                    return .immediate(.failure(.init(messageKey: .customNetworkRepairRequired, code: ProviderResponseError.internalErrorCode)))
                case .inserted, .conflict:
                    return .immediate(.failure(.init(messageKey: .somethingWentWrong)))
                }
            }
            return .immediate(.ethereumChain(String.hex(chainId, withPrefix: true)))
        case .catalogOwnedButUnavailable:
            return .immediate(.failure(.init(messageKey: .somethingWentWrong)))
        case .unknown:
            guard chainToAdd.defaultRpcURL != nil else {
                return .immediate(.failure(.init(messageKey: .somethingWentWrong)))
            }
            return .approvalRequired
        }
    }

    static func completeApprovedChainAddition(
        permit: ExtensionBridge.ApprovedExecutionPermit,
        catalogResolution: (Int) -> EthereumNetworkResolution,
        insertNetwork: (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult
    ) -> ExtensionRequestFileStore.ChainAdditionCompletion {
        let failure = ExtensionRequestFileStore.ChainAdditionCompletion.failed(.init(messageKey: .somethingWentWrong))
        guard permit.isExecuting,
              case .addEthereumChain(let action) = permit.approval.kind,
              case .ethereum(let body) = permit.request.body,
              body.method == .addEthereumChain,
              let chainId = Int(hexString: action.chainToAdd.chainId), chainId > 0 else { return failure }
        switch catalogResolution(chainId) {
        case .resolved(let network) where network.source != .custom:
            return action.matches(network) ? .completed : failure
        case .catalogOwnedButUnavailable:
            return failure
        case .resolved, .unknown:
            switch insertNetwork(action.chainToAdd) {
            case .inserted, .matching:
                return .completed
            case .repairRequired:
                return .failed(.init(messageKey: .customNetworkRepairRequired, code: ProviderResponseError.internalErrorCode))
            case .busy:
                return .busy
            case .conflict, .unavailable:
                return failure
            }
        }
    }

    static func transactionBroadcastResponse(
        to request: SafariRequest,
        expectedHash: String,
        recoveryResponse: ResponseToExtension,
        result: BroadcastResult
    ) -> ResponseToExtension {
        switch result {
        case .accepted(let hash):
            guard hash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                return recoveryResponse
            }
            return response(
                to: request,
                result: .string(expectedHash)
            )
        case .rejected(.ethereum(let failure)):
            guard case .rpc(.serverError) = failure else { return recoveryResponse }
            let error = providerError(for: failure)
            return ResponseToExtension(
                for: request,
                payload: .error(error),
                oversizedErrorFallback: .init(messageKey: .failedToSend, code: error.code)
            ).rulingOutEthereumSubmission()
        case .notSubmitted(.ethereum(.rpc(.notSubmitted))):
            return transactionNotSubmittedResponse(to: request)
        case .submissionUnknown(.ethereum(.rpc(.serverError(let code, let message, let dataJSON)))):
            return response(to: request, error: .init(
                messageKey: .transactionSubmissionStatusUnknown,
                code: ProviderResponseError.transactionSubmissionUnknownCode,
                context: .transactionRPCError(hash: expectedHash, code: code, message: message, dataJSON: dataJSON),
                detail: message
            ))
        default:
            return recoveryResponse
        }
    }

    static func transactionNotSubmittedResponse(to request: SafariRequest) -> ResponseToExtension {
        response(to: request, error: providerError(for: .rpc(.notSubmitted))).rulingOutEthereumSubmission()
    }

    static func transactionSubmissionUnknownResponse(
        to request: SafariRequest,
        transactionHash: String? = nil
    ) -> ResponseToExtension {
        response(to: request, error: .ethereumSubmissionUnknown(hash: transactionHash))
    }

    private static func response(
        to request: SafariRequest,
        result: ResponseToExtension.Result,
        mutation: ResponseToExtension.ConfigurationMutation? = nil
    ) -> ResponseToExtension {
        return ResponseToExtension(for: request, payload: .result(result), mutation: mutation)
    }

    private static func response(
        to request: SafariRequest,
        error: ProviderResponseError
    ) -> ResponseToExtension {
        return ResponseToExtension(for: request, payload: .error(error))
    }

    private static func immediateFailure(
        to request: SafariRequest,
        error: ProviderResponseError
    ) -> ImmediateResolution {
        .failure(error)
    }

    private static func immediateGenericFailure(to request: SafariRequest) -> ImmediateResolution {
        .failure(.init(messageKey: .somethingWentWrong))
    }
}


import WalletDomain
import WalletAuthority
// ∅ 2026 lil org

import Foundation

@MainActor
public final class PopupApprovalStatePresenter {
    public struct Environment: Sendable {
        let networks: @MainActor @Sendable () -> [EthereumNetwork]
        let customNetworks: @MainActor @Sendable () -> [EthereumNetwork]
        let price: @MainActor @Sendable (EthereumNetwork) -> Double?
        let accountName: @MainActor @Sendable (String, WalletAccount) -> String
        let icon: @MainActor @Sendable (WalletAccount) -> String?
        let transactionValue: @MainActor @Sendable (Transaction, ResolvedEthereumNetwork, Double?) -> String?
        let transactionFeeLines: @MainActor @Sendable (Transaction, ResolvedEthereumNetwork, Double?) -> [String]
        let transactionDataInterpretation: @MainActor @Sendable (Transaction) -> String?
        let solanaClusterDescription: @MainActor @Sendable (SolanaClusterOptions, Solana.Cluster) -> String
        let approvalSubjectTitle: @MainActor @Sendable (ApprovalSubject) -> String
        let transactionNotice: @MainActor @Sendable (TransactionReviewNotice) -> PopupTransactionNotice
        let popupStrings: [String: String]
        let layoutDirection: PopupQueueResponse.LayoutDirection

        public init(
            networks: @escaping @MainActor @Sendable () -> [EthereumNetwork],
            customNetworks: @escaping @MainActor @Sendable () -> [EthereumNetwork],
            price: @escaping @MainActor @Sendable (EthereumNetwork) -> Double?,
            accountName: @escaping @MainActor @Sendable (String, WalletAccount) -> String,
            icon: @escaping @MainActor @Sendable (WalletAccount) -> String?,
            transactionValue: @escaping @MainActor @Sendable (Transaction, ResolvedEthereumNetwork, Double?) -> String?,
            transactionFeeLines: @escaping @MainActor @Sendable (Transaction, ResolvedEthereumNetwork, Double?) -> [String],
            transactionDataInterpretation: @escaping @MainActor @Sendable (Transaction) -> String?,
            solanaClusterDescription: @escaping @MainActor @Sendable (SolanaClusterOptions, Solana.Cluster) -> String,
            approvalSubjectTitle: @escaping @MainActor @Sendable (ApprovalSubject) -> String,
            transactionNotice: @escaping @MainActor @Sendable (TransactionReviewNotice) -> PopupTransactionNotice,
            popupStrings: [String: String],
            layoutDirection: PopupQueueResponse.LayoutDirection
        ) {
            self.networks = networks
            self.customNetworks = customNetworks
            self.price = price
            self.accountName = accountName
            self.icon = icon
            self.transactionValue = transactionValue
            self.transactionFeeLines = transactionFeeLines
            self.transactionDataInterpretation = transactionDataInterpretation
            self.solanaClusterDescription = solanaClusterDescription
            self.approvalSubjectTitle = approvalSubjectTitle
            self.transactionNotice = transactionNotice
            self.popupStrings = popupStrings
            self.layoutDirection = layoutDirection
        }
    }

    private static let accountsPerPage = 32
    private static let networksPerPage = 64
    private let iconDataURLs = NSCache<NSString, NSString>()
    private let environment: Environment
    private let messages: AuthorityMessages
    private var networkCatalog = [EthereumNetwork]()
    private var customNetworkIDs = Set<Int>()
    private var networkCatalogRevision = UUID()
    private var messagePages: (reviewToken: UUID, pages: PopupMessagePages)?

    init(environment: Environment, messages: AuthorityMessages) {
        self.messages = messages
        self.environment = environment
        iconDataURLs.countLimit = 64
        iconDataURLs.totalCostLimit = 2 * 1024 * 1024
    }

    nonisolated static func errorState(
        id: Int,
        actions: [PopupApprovalState.RecoveryAction] = [.retry],
        host: String? = nil,
        error: String
    ) -> PopupApprovalState {
        PopupApprovalState(
            id: id,
            host: host,
            content: .error(message: error, actions: actions)
        )
    }

    func pendingResponse(
        requests: [PopupPendingRequest] = [],
        completedResponses: [PopupCompletedResponse] = []
    ) -> PopupQueueResponse {
        PopupQueueResponse(
            requests: requests,
            completedResponses: completedResponses,
            strings: environment.popupStrings,
            layoutDirection: environment.layoutDirection
        )
    }

    func completedResponse(_ snapshot: ExtensionBridge.Snapshot) -> PopupCompletedResponse {
        PopupCompletedResponse(
            id: snapshot.handle.id,
            host: snapshot.host,
            configurationKey: snapshot.configurationKey,
            requestToken: snapshot.handle.requestToken
        )
    }

    func pendingRequest(_ snapshot: ExtensionBridge.Snapshot) -> PopupPendingRequest {
        PopupPendingRequest(
            id: snapshot.handle.id,
            host: snapshot.host,
            receivedAt: snapshot.createdAt.timeIntervalSince1970,
            sequence: snapshot.sequence,
            requestToken: snapshot.handle.requestToken,
            enqueueAttempt: snapshot.enqueueAttempt,
            configurationKey: snapshot.configurationKey,
            provider: snapshot.request?.provider ?? .unknown
        )
    }

    func state(
        id: Int,
        host: String? = nil,
        presentation: PopupAuthorityState.Content,
        transactionMutationAllowed: Bool = false,
        accountPage: Int = 0,
        networkPage: Int = 0,
        messagePage: Int = 0,
        messageReviewToken: UUID? = nil
    ) -> PopupApprovalState {
        let content: PopupApprovalState.Content
        switch presentation {
        case .review(let review):
            return reviewState(
                id: id,
                host: host,
                review: review,
                transactionMutationAllowed: transactionMutationAllowed,
                accountPage: accountPage,
                networkPage: networkPage,
                messagePage: review.reviewToken == messageReviewToken ? messagePage : 0
            )
        case .authenticating: content = .authenticating
        case .working: content = .working
        case .missing: content = .missing
        case .error(let message, let actions):
            content = .error(message: messages[message], actions: actions)
        }
        return PopupApprovalState(id: id, host: host, content: content)
    }

    func secureSetupRequiredState(id: Int, host: String) -> PopupApprovalState {
        Self.errorState(
            id: id,
            actions: [.retry, .reject],
            host: host,
            error: messages[.secureApprovalSetupRequired]
        )
    }

    private func reviewState(
        id: Int,
        host: String?,
        review: PopupReviewSnapshot,
        transactionMutationAllowed: Bool,
        accountPage: Int,
        networkPage: Int,
        messagePage: Int
    ) -> PopupApprovalState {
        let content: PopupReview.Content
        var actions: [PopupApprovalState.Action] = [.approve, .reject]
        switch review.content {
        case .selectAccount(let action, let draft), .switchAccount(let action, let draft):
            content = .accountSelection(selectionReview(action: action, draft: draft,
                reviewCatalog: review.reviewCatalog, requestedPage: accountPage, requestedNetworkPage: networkPage))
        case .approveMessage(let action):
            content = .signMessage(messageReview(action: action, reviewToken: review.reviewToken,
                requestedPage: messagePage))
        case .approveTransaction(let action, let transaction):
            actions = [.reject]
            let snapshot = transaction.snapshot
            if snapshot.canApprove { actions.insert(.approve, at: 0) }
            if transactionMutationAllowed {
                if snapshot.canEdit { actions.append(.editTransaction) }
                if snapshot.allowsMutation && snapshot.transaction.feeBasisBaseFeePerGas != nil {
                    actions.append(.setTransactionSpeed)
                }
                if snapshot.canRetryPreparation { actions.append(.retryTransaction) }
            }
            content = .sendTransaction(transactionReview(
                transactionSession: transaction,
                action: action
            ))
        case .addEthereumChain(let action):
            content = .addChain(PopupChainReview(
                chainName: ApprovalTextSanitizer.inline(action.chainToAdd.chainName),
                rpcURL: action.chainToAdd.defaultRpcUrl,
                chainId: action.chainToAdd.chainId,
                currencySymbol: ApprovalTextSanitizer.currencySymbol(action.chainToAdd.nativeCurrency.symbol),
                currencyDecimals: action.chainToAdd.nativeCurrency.decimals
            ))
        }
        return PopupApprovalState(
            id: id,
            host: host,
            content: .review(PopupReview(
                reviewToken: review.reviewToken,
                title: title(for: review.content),
                content: content
            ), actions: actions, feedback: review.feedback.map { messages[$0] })
        )
    }

    private func title(for content: PopupReviewSnapshot.Content) -> String {
        switch content {
        case .selectAccount: return messages[.connectWallet]
        case .switchAccount: return messages[.switchAccount]
        case .approveMessage(let action): return environment.approvalSubjectTitle(action.subject)
        case .approveTransaction: return messages[.sendTransaction]
        case .addEthereumChain: return messages[.addNetwork]
        }
    }

    private func selectionReview(
        action: SelectAccountAction,
        draft: PopupReviewSnapshot.Selection,
        reviewCatalog: WalletReviewCatalog?,
        requestedPage: Int,
        requestedNetworkPage: Int
    ) -> PopupSelectionReview {
        let candidates = (reviewCatalog?.orderedAccounts ?? []).filter {
            action.coinType == nil || $0.account.coin == action.coinType
        }
        let pageCount = max(1, (candidates.count + Self.accountsPerPage - 1) / Self.accountsPerPage)
        let page = min(max(0, requestedPage), pageCount - 1)
        var accounts = [PopupSelectableAccount]()
        for specific in candidates.dropFirst(page * Self.accountsPerPage).prefix(Self.accountsPerPage) {
            let account = specific.account
            accounts.append(PopupSelectableAccount(
                display: accountModel(
                    walletId: specific.walletId,
                    account: account
                ),
                walletId: specific.walletId,
                address: account.address,
                coin: account.coin.correspondingInpageProvider,
                derivationPath: account.derivationPath,
                isSelected: draft.selectedAccounts.contains(specific)
            ))
        }
        let canSelectNetwork = action.coinType.map { $0 == .ethereum } ?? (
            action.initiallyConnectedProviders.contains(.ethereum) ||
                draft.selectedAccounts.contains { $0.account.coin == .ethereum } ||
                candidates.contains { $0.account.coin == .ethereum }
        )
        let networks = canSelectNetwork ? networksList(selected: draft.network, requestedPage: requestedNetworkPage) : nil
        return PopupSelectionReview(
            accounts: accounts,
            accountPage: page,
            accountPageCount: pageCount,
            selectedAccounts: candidates.filter { draft.selectedAccounts.contains($0) }
                .map(InternalSafariRequest.SelectedAccount.init),
            networks: networks?.options,
            networkPage: networks?.page ?? 0,
            networkPageCount: networks?.pageCount ?? 1,
            networkCatalogRevision: networkCatalogRevision,
            canSelectNetwork: canSelectNetwork,
            allowsEmptySelection: !action.initiallyConnectedProviders.isEmpty,
            emptyMessage: accounts.isEmpty ? action.coinType.map {
                String(format: messages[.addAccountToConnect], $0.name)
            } : nil,
            primaryTitle: action.initiallyConnectedProviders.isEmpty ? messages[.connect] : nil
        )
    }

    private func messageReview(action: SignMessageAction, reviewToken: UUID, requestedPage: Int) -> PopupMessageReview {
        let pages: PopupMessagePages
        if let cached = messagePages, cached.reviewToken == reviewToken,
           cached.pages.text.utf8.elementsEqual(action.meta.utf8) {
            pages = cached.pages
        } else {
            pages = PopupMessagePages(action.meta)
            messagePages = (reviewToken, pages)
        }
        let page = min(max(0, requestedPage), pages.count - 1)
        return PopupMessageReview(
            meta: pages[page],
            messagePage: page,
            messagePageCount: pages.count,
            account: accountModel(walletId: action.walletId, account: action.account),
            clusterSelection: action.solanaClusterOptions.map { selection in
                PopupClusterSelection(
                    clusters: selection.clusters.map { cluster in
                        PopupClusterOption(
                            value: cluster,
                            label: environment.solanaClusterDescription(selection, cluster),
                            isSelected: cluster == selection.suggestedCluster
                        )
                    },
                    requiresSelection: selection.suggestedCluster == nil
                )
            }
        )
    }

    private func transactionReview(
        transactionSession: PopupReviewSnapshot.PreparedTransaction,
        action: SendTransactionAction
    ) -> PopupTransactionReview {
        let chain = action.chain
        let snapshot = transactionSession.snapshot
        let transaction = snapshot.transaction
        let price = environment.price(chain)
        var feeLines = environment.transactionFeeLines(transaction, action.resolvedNetwork, price)
        if snapshot.phase == .idle || snapshot.phase == .preparing {
            feeLines.append(messages[.calculating].withEllipsis)
        }
        let canBackOffRefresh: Bool
        switch snapshot.phase {
        case .ready, .failed, .finished:
            canBackOffRefresh = true
        case .idle, .preparing, .editing, .reserved, .preflighting:
            canBackOffRefresh = false
        }
        var review = PopupTransactionReview(
            account: accountModel(walletId: action.walletId, account: action.account),
            networkName: ApprovalTextSanitizer.inline(chain.name),
            destination: transaction.to,
            balance: transactionSession.balance,
            valueLine: environment.transactionValue(transaction, action.resolvedNetwork, price),
            feeLines: feeLines,
            dataInterpretation: environment.transactionDataInterpretation(transaction),
            canBackOffRefresh: canBackOffRefresh,
            slider: PopupTransactionSlider(
                visible: chain.isEthMainnet && snapshot.hasGasSpeedInfo,
                position: snapshot.gasSliderPosition,
                maximum: GasSpeedConfiguration.maximumSliderPosition
            ),
            editor: editorModel(transaction: transaction, suggestedFee: snapshot.latestWalletSuggestedFee),
            notice: snapshot.notice.map(environment.transactionNotice)
        )
        review.rawTransactionData = transaction.data
        return review
    }

    private func editorModel(
        transaction: Transaction,
        suggestedFee: PreparedTransactionFee?
    ) -> PopupTransactionEditor {
        let fields = transaction.editableFields
        let fee: PopupTransactionEditor.Fee = transaction.usesEIP1559Fees
            ? .eip1559(maxPriorityFeePerGasGwei: fields.maxPriorityFeePerGasGwei, maxFeePerGasGwei: fields.maxFeePerGasGwei)
            : .legacy(gasPriceGwei: fields.gasPriceGwei)
        let suggested: PopupTransactionEditor.Fee? = suggestedFee.map {
            switch $0 {
            case .legacy(let gasPrice):
                return .legacy(gasPriceGwei: Transaction.editableGwei(fromWei: gasPrice) ?? "")
            case .eip1559(let priority, let maximum):
                return .eip1559(
                    maxPriorityFeePerGasGwei: Transaction.editableGwei(fromWei: priority) ?? "",
                    maxFeePerGasGwei: Transaction.editableGwei(fromWei: maximum) ?? ""
                )
            }
        }
        return .init(nonce: fields.nonce, fee: fee, suggestedFee: suggested)
    }

    private func accountModel(
        walletId: String,
        account: WalletAccount
    ) -> PopupDisplayAccount {
        PopupDisplayAccount(
            name: String(String.UnicodeScalarView(environment.accountName(walletId, account).unicodeScalars.prefix(256))),
            croppedAddress: account.croppedAddress,
            icon: iconDataURL(for: account)
        )
    }

    private func networksList(selected: EthereumNetwork?, requestedPage: Int) -> (options: [PopupNetworkOption], page: Int, pageCount: Int) {
        var seen = Set<Int>()
        var networks = environment.networks().filter { seen.insert($0.chainId).inserted }
        let customChainIds = Set(environment.customNetworks().map(\.chainId)).intersection(seen)
        if networks != networkCatalog || customChainIds != customNetworkIDs {
            networkCatalog = networks
            customNetworkIDs = customChainIds
            networkCatalogRevision = UUID()
        }
        if let selected,
           let selectedIndex = networks.firstIndex(where: { $0.chainId == selected.chainId }) {
            networks.insert(networks.remove(at: selectedIndex), at: 0)
        }
        let pageCount = max(1, (networks.count + Self.networksPerPage - 1) / Self.networksPerPage)
        let page = min(max(0, requestedPage), pageCount - 1)
        let options = networks.dropFirst(page * Self.networksPerPage).prefix(Self.networksPerPage).map { network in
            PopupNetworkOption(
                chainId: network.chainIdHexString,
                name: ApprovalTextSanitizer.inline(network.name, maxLength: 256),
                isCustom: customChainIds.contains(network.chainId),
                isSelected: network.chainId == selected?.chainId
            )
        }
        return (options, page, pageCount)
    }

    private func iconDataURL(for account: WalletAccount) -> String? {
        let key = account.coin.correspondingInpageProvider.rawValue + "|" + account.address
        if let cached = iconDataURLs.object(forKey: key as NSString) {
            return cached as String
        }
        guard let dataURL = environment.icon(account) else { return nil }
        iconDataURLs.setObject(
            dataURL as NSString,
            forKey: key as NSString,
            cost: dataURL.utf8.count
        )
        return dataURL
    }
}


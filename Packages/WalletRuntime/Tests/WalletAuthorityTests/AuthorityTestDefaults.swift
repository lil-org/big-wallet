import Foundation
import WalletDomain
import XCTest
@testable import WalletAuthority
#if SWIFT_PACKAGE
import WalletRuntimeTestSupport
#endif

enum AuthorityTestNetworks {
    static let resolver = RuntimeTestCatalog.resolver()

    static var ethereum: EthereumNetwork? { resolver.network(chainId: 1) }
    static var pinned: [EthereumNetwork] { [1, 7777777, 10, 8453, 42161].compactMap { resolver.network(chainId: $0) } }
    static var ordered: [EthereumNetwork] { resolver.allNetworks }
    static var custom: [EthereumNetwork] { resolver.visibleCustomNetworks }
    static var mainnets: [EthereumNetwork] { resolver.bundledNetworks.filter { !$0.isTestnet && ![1, 7777777, 10, 8453, 42161].contains($0.chainId) } }
    static var testnets: [EthereumNetwork] { resolver.bundledNetworks.filter(\.isTestnet) }

    static func withChainIdHex(_ chainID: String?) -> EthereumNetwork? {
        resolver.network(chainIdHex: chainID)
    }
}

struct AuthorityTestSolanaEndpoints: SolanaEndpointResolving {
    func endpoint(for cluster: Solana.Cluster) -> SolanaRPCEndpoint? {
        SolanaRPCEndpoint(url: URL(string: "https://solana.example/\(cluster.rawValue)")!, allowsAlchemyAuthorization: false)
    }

    var snapshot: [Solana.Cluster: SolanaRPCEndpoint] {
        Dictionary(uniqueKeysWithValues: Solana.Cluster.allCases.compactMap { cluster in
            endpoint(for: cluster).map { (cluster, $0) }
        })
    }
}

@MainActor
func requestProcessorForTesting(
    ethereumNetworkResolver: @escaping @Sendable (Int) async -> ApprovalNetworkResolution = {
        AuthorityTestNetworks.resolver.approvalResolution(chainId: $0)
    },
    customDefinitionResult: @escaping @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult = { _ in .unavailable },
    solanaEndpoints: any SolanaEndpointResolving = AuthorityTestSolanaEndpoints(),
    solana: SolanaSigner? = nil,
    ethereumSigningContent: @escaping @Sendable (SafariRequest.Ethereum) -> SigningReviewContent? = {
        EthereumDappRequestProcessor.signingReviewContent(for: $0)
    },
    ethereumTransactionParsing: @escaping @Sendable (SafariRequest.Ethereum) -> Result<TransactionDraft, TransactionParsingError> = {
        $0.transactionParsingResult
    }
) -> DappRequestProcessor {
    DappRequestProcessor(
        ethereumNetworkResolver: ethereumNetworkResolver,
        customDefinitionResult: customDefinitionResult,
        solanaEndpoints: solanaEndpoints,
        solanaSummaryLabels: .english,
        solana: solana ?? SolanaSigner(),
        ethereumSigningContent: ethereumSigningContent,
        ethereumTransactionParsing: ethereumTransactionParsing
    )
}

@MainActor
func prepareRequestSynchronouslyForTesting(
    _ processor: DappRequestProcessor,
    binding: ExtensionBridge.RequestBinding,
    catalog: WalletReviewCatalog?,
    ethereumNetworkResolver: (Int) -> ApprovalNetworkResolution = AuthorityTestNetworks.resolver.approvalResolution
) -> DappRequestPreparation {
    let content: SigningReviewContent?
    let transactionParsingResult: Result<TransactionDraft, TransactionParsingError>?
    if case .ethereum(let body) = binding.request.body {
        content = EthereumDappRequestProcessor.signingReviewContent(for: body)
        transactionParsingResult = body.method == .signTransaction ? body.transactionParsingResult : nil
    } else {
        content = nil
        transactionParsingResult = nil
    }
    return processor.resolvePreparation(binding, catalog: catalog, ethereumSigningContent: content,
        ethereumTransactionParsingResult: transactionParsingResult,
        ethereumNetworkResolver: ethereumNetworkResolver)
}

@MainActor
func resolveApprovalForTesting(
    _ consent: ReviewConsent,
    refreshWalletCatalog: @MainActor () async -> WalletReviewCatalog?,
    networkResolver: @MainActor (Int) async -> ApprovalNetworkResolution = { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
    customDefinitionResult: @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult = { _ in .unavailable },
    isCurrent: @MainActor () -> Bool = { true }
) async -> DurableApprovalExecutor.Resolution {
    await DappApprovalResolver.resolve(consent, refreshWalletCatalog: refreshWalletCatalog,
        networkResolver: networkResolver, customDefinitionResult: customDefinitionResult, isCurrent: isCurrent)
}

func storeDependenciesForTesting(
    messages: AuthorityMessages = .testingEnglish,
    clock: @escaping @Sendable () -> Date = Date.init,
    systemUptime: (@Sendable () -> TimeInterval)? = nil,
    continuousTime: (@Sendable () -> TimeInterval)? = nil,
    token: @escaping @Sendable () -> UUID = UUID.init,
    revocationEpoch: @escaping @Sendable () -> UUID = UUID.init,
    crossProcessLock: AuthorityFileLock? = nil,
    crossProcessLockTimeoutNanoseconds: UInt64 = 1_000_000_000,
    crossProcessLockPollNanoseconds: UInt64 = 10_000_000,
    fileIO: ExtensionRequestStoreFiles.IO? = nil,
    accountAvailability: @escaping WalletAccountAvailability.Acquire = { _ in .init(validate: { true }) },
    networkAvailability: @escaping WalletAccountAvailability.AcquireNetwork = { _ in .init(validate: { true }) },
    ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution = AuthorityTestNetworks.resolver.approvalResolution,
    completeChainAddition: @escaping ExtensionRequestExecution.CompleteChainAddition = { _ in .failed(.init(messageKey: .somethingWentWrong)) },
    resolveImmediate: @escaping ExtensionRequestExecution.ResolveImmediate = {
        $0.response(for: $1, networkResolver: AuthorityTestNetworks.resolver.resolution)
    }
) -> ExtensionRequestFileStore.Dependencies {
    .init(messages: messages, clock: clock, systemUptime: systemUptime ?? { ProcessInfo.processInfo.systemUptime },
        continuousTime: continuousTime ?? systemUptime ?? ExtensionRequestFileStore.Dependencies.continuousTimeSinceBoot,
        token: token, revocationEpoch: revocationEpoch,
        crossProcessLock: crossProcessLock,
        crossProcessLockTimeoutNanoseconds: crossProcessLockTimeoutNanoseconds,
        crossProcessLockPollNanoseconds: crossProcessLockPollNanoseconds, fileIO: fileIO,
        accountAvailability: accountAvailability,
        networkAvailability: networkAvailability,
        ethereumNetworkResolver: ethereumNetworkResolver,
        completeChainAddition: completeChainAddition, resolveImmediate: resolveImmediate)
}

struct RejectingBroadcastForTesting: SignedTransactionBroadcasting {
    func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
        XCTFail("Unexpected transaction broadcast")
        switch request {
        case .ethereum: return .notSubmitted(.ethereum(.rpc(.notSubmitted)))
        case .solana: return .notSubmitted(.solana(.notSubmitted))
        }
    }
}

@MainActor
func exportMnemonicForTesting(manager: WalletsManager, wallet: WalletSnapshot) async throws -> String {
    let challenge = try await manager.makeExportChallenge(wallet: wallet, kind: .mnemonic)
    let authorization = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
    let secret = try await manager.exportMnemonic(wallet: wallet, authorization: authorization)
    defer { secret.invalidate() }
    var text: String?
    secret.withText { text = $0 }
    return try XCTUnwrap(text)
}

@MainActor
func exportPrivateKeyForTesting(manager: WalletsManager, wallet: WalletSnapshot, account: WalletAccount? = nil) async throws -> String {
    let challenge = try await manager.makeExportChallenge(wallet: wallet, account: account, kind: .privateKey)
    let authorization = try XCTUnwrap(challenge.issueGrant(for: challenge.authorityID, credentialIdentity: .init(status: { .current })))
    let secret = try await manager.exportPrivateKey(wallet: wallet, account: account, authorization: authorization)
    defer { secret.invalidate() }
    var text: String?
    secret.withText { text = $0 }
    return try XCTUnwrap(text)
}

func preflightedTransactionForTesting(
    _ transaction: TransactionDraft,
    reviewedNetwork: ResolvedEthereumNetwork,
    approvedAccount: WalletAccountDescriptor,
    deadline: ContinuousClock.Instant = .now + .seconds(30)
) -> PreflightedTransaction? {
    guard let review = ReviewedTransaction(transaction, reviewedNetwork: reviewedNetwork, approvedAccount: approvedAccount) else {
        return nil
    }
    return PreflightedTransaction(review: review, currentBaseFeePerGas: transaction.currentBaseFeePerGas,
                                  nextBaseFeePerGas: transaction.nextBaseFeePerGas, deadline: deadline)
}

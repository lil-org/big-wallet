// ∅ 2026 lil org

import Foundation
import CryptoKit
import Synchronization
import XCTest
@testable import WalletAuthority
import WalletDomain
import WalletRuntimeTestSupport

private let dappRequestAdmissionDeadline = 2_000_000_900_000

@MainActor
final class DappRequestProcessorTests: XCTestCase {

    func testAdmissionDiscardsUnrelatedParametersBeforeFingerprinting() throws {
        func ingress(_ provider: String, _ name: String, _ fields: [String: Any]) throws -> ExtensionBridge.Ingress {
            let body: [String: Any] = provider == "ethereum"
                ? ["address": "", "object": fields]
                : ["publicKey": "", "object": ["params": fields]]
            let raw: [String: Any] = [
                "id": 1, "name": name, "provider": provider, "body": body,
                "host": "example.com", "configurationKey": "https://example.com",
                "enqueueAttempt": String(repeating: "0", count: 32),
                "admissionDeadline": dappRequestAdmissionDeadline,
                "workflowVersion": ExtensionBridge.workflowVersion,
                "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 0, "solana": 0]],
            ]
            let request = try XCTUnwrap(SafariRequest(json: raw))
            guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
                request: request, rawObject: raw, responseOwner: testDocumentResponseOwner
            ) else { throw CocoaError(.coderInvalidValue) }
            return ingress
        }

        let cases: [(String, String, [String: Any], [String: Any])] = [
            ("ethereum", "requestAccounts", [:], ["padding": "x"]),
            ("ethereum", "switchEthereumChain", ["chainId": "0xa"], ["rpcUrls": ["https://rpc.example"]]),
            ("ethereum", "signTypedMessage", ["raw": "{}"], ["extra": 1]),
            ("solana", "connect", ["onlyIfTrusted": true], ["message": "ff"]),
            ("solana", "signMessage", ["message": "01", "messageEncoding": "hex"], ["options": ["unrelated": 1]]),
        ]
        for (provider, name, fields, extra) in cases {
            let original = try ingress(provider, name, fields)
            let changed = try ingress(provider, name, fields.merging(extra) { _, new in new })
            XCTAssertEqual(original.canonicalPayload.json as NSDictionary, changed.canonicalPayload.json as NSDictionary, name)
            XCTAssertEqual(original.fingerprint, changed.fingerprint, name)
        }
        let broadcast = try ingress("solana", "signAndSendTransaction",
                                    ["transaction": "2", "options": ["maxRetries": 4, "irrelevant": [1, 2]]])
        let filtered = try ingress("solana", "signAndSendTransaction", ["transaction": "2", "options": ["maxRetries": 4]])
        XCTAssertEqual(broadcast.fingerprint, filtered.fingerprint)
        let silent = try ingress("solana", "connect", ["onlyIfTrusted": true])
        let interactive = try ingress("solana", "connect", ["onlyIfTrusted": false])
        XCTAssertNotEqual(silent.fingerprint, interactive.fingerprint)
    }

    func testEthereumApprovalProjectionMatchesBrowserAndSurvivesReplay() throws {
        let fixtures = try XCTUnwrap(JSONSerialization.jsonObject(with: RuntimeTestResources.ethereumApprovalFixture()) as? [[String: Any]])
        for fixture in fixtures {
            let method = try XCTUnwrap(fixture["name"] as? String)
            let source = try XCTUnwrap(fixture["source"] as? [String: Any])
            let request = try ethereumRequest(method: method, address: "", parameters: source)
            guard case .ethereum(let body) = request.body else { return XCTFail("Expected an Ethereum request") }
            if let code = fixture["error"] as? Int {
                XCTAssertNil(body.parameters)
                if body.method == .signTransaction {
                    guard case .failure(let error) = body.transactionParsingResult else { return XCTFail("Expected a rejected transaction") }
                    XCTAssertEqual(EthereumDappRequestProcessor.transactionProviderError(for: error).code, code)
                } else {
                    XCTAssertNil(body.networkProposal)
                }
                continue
            }
            let expected = try XCTUnwrap(fixture["expected"] as? [String: Any])
            XCTAssertEqual(body.parameters as NSDictionary?, expected as NSDictionary)
            let restored = try XCTUnwrap(SafariRequest.Ethereum(name: method, json: ["address": "", "object": expected]))
            XCTAssertEqual(restored.parameters as NSDictionary?, expected as NSDictionary)
            if body.method == .signTransaction {
                let transaction = try body.transactionParsingResult.get()
                XCTAssertEqual(transaction.data, expected["data"] as? String)
                XCTAssertNil(transaction.nonce)
            } else {
                XCTAssertEqual(body.networkProposal?.rpcUrls, expected["rpcUrls"] as? [String])
                XCTAssertEqual(body.networkProposal?.blockExplorerUrls, [])
            }
        }
    }

    func testImmediateResultsCannotCompleteSigningOrGrantAnotherAccount() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let signing = try ethereumRequest(
            method: "signPersonalMessage", address: account.address,
            parameters: ["data": "0x01"]
        )
        XCTAssertNil(ImmediateResolution.existingEthereumAccounts.response(for: signing))
        XCTAssertNil(ImmediateResolution.existingSolanaConnection.response(for: signing))
        XCTAssertNil(ImmediateResolution.ethereumRecoveredAddress(account.address).response(for: signing))
        XCTAssertNil(ImmediateResolution.ethereumChain("0x1").response(for: signing))
        let request = try ethereumRequest(method: "requestAccounts")
        XCTAssertNil(ImmediateResolution.existingEthereumAccounts.response(for: request))
        let unknown = try addEthereumChainRequest(chainId: "0x7ffffffffffffffe").request
        XCTAssertNil(ImmediateResolution.ethereumChain("0x7ffffffffffffffe").response(for: unknown))
    }

    func testSolanaRevocationRequiresExplicitMatchingImmediateDenial() throws {
        let request = try solanaRequest(method: "connect", publicKey: "existing")
        let failure = try XCTUnwrap(ImmediateResolution.failure(.init(
            message: AuthorityMessages.testingEnglish[.providerNotReady], code: 4100,
            context: .unauthorizedPublicKey("existing")
        )).response(for: request))
        XCTAssertNil(failure.mutation)
        XCTAssertFalse(failure.authorizationFailure)
        XCTAssertNil(ImmediateResolution.solanaAuthorizationDenied(publicKey: "different").response(for: request))
        let denial = try XCTUnwrap(ImmediateResolution.solanaAuthorizationDenied(publicKey: "existing").response(for: request))
        XCTAssertEqual(denial.mutation, .revokeSolana("existing"))
        XCTAssertTrue(denial.authorizationFailure)
    }

    func testAcceptedConsentCannotAuthorizeAgainAfterRollback() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 41, name: "requestAccounts", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": [:]]
        )
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected account review") }
        let review = ApprovalReview(intent: intent)
        let selection = DappApprovalDecision.AccountSelection(
            accounts: [WalletAccountDescriptor(walletID: "wallet", account: account)], ethereumNetwork: AuthorityTestNetworks.ethereum
        )
        let consent = try XCTUnwrap(review.acceptAccounts(selection: selection, approvedAt: fixture.now))
        XCTAssertNil(review.acceptAccounts(selection: selection, approvedAt: fixture.now))
        let context = ApprovalResolutionContext(
            accounts: catalog.orderedAccounts, selectionNetwork: AuthorityTestNetworks.ethereum
        )
        let first = try consent.resolve(context: context).get()
        let copy = try consent.resolve(context: context).get()
        guard case .claimed(let claim) = fixture.store.execution.claim(handle: snapshot.handle),
              claim.adoptForExecution(),
              case .authorized(let firstPermit) = fixture.store.execution.authorize(claim: claim, approval: first) else {
            return XCTFail("Expected the accepted review to authorize")
        }
        XCTAssertEqual(fixture.store.execution.abandon(permit: firstPermit), .persisted)
        guard case .claimed(let nextClaim) = fixture.store.execution.claim(handle: snapshot.handle),
              nextClaim.adoptForExecution() else {
            return XCTFail("Expected a new execution claim")
        }
        guard case .ownershipLost = fixture.store.execution.authorize(claim: nextClaim, approval: copy) else {
            return XCTFail("Copies of an accepted consent must share authorization consumption")
        }
        XCTAssertEqual(fixture.store.execution.abandon(claim: nextClaim), .persisted)
        let invalidated = ApprovalReview(intent: intent)
        invalidated.invalidate()
        XCTAssertNil(invalidated.acceptAccounts(selection: selection, approvedAt: fixture.now))
    }

    func testExecutorAbandonRetiresConsentWithoutIssuingAnExecutionPermit() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 44, name: "requestAccounts", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": [:]]
        )
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected account review") }
        let review = ApprovalReview(intent: intent)
        let selection = DappApprovalDecision.AccountSelection(
            accounts: [WalletAccountDescriptor(walletID: "wallet", account: account)], ethereumNetwork: AuthorityTestNetworks.ethereum
        )
        let consent = try XCTUnwrap(review.acceptAccounts(selection: selection, approvedAt: fixture.now))
        guard case .claimed(let claim) = fixture.store.execution.claim(handle: snapshot.handle) else {
            return XCTFail("Expected execution claim")
        }
        let executor = DurableApprovalExecutor(
            store: ExtensionBridge(store: fixture.store),
            environment: .init(
                requestProcessor: requestProcessorForTesting(),
                broadcaster: RejectingBroadcastForTesting(),
                clock: { fixture.now }
            )
        )
        let result = await executor.execute(claim: claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: consent, signing: nil)
        }, resolve: { _ in .abandon })
        XCTAssertEqual(result, .finished(.abandoned))
        let context = ApprovalResolutionContext(
            accounts: catalog.orderedAccounts, selectionNetwork: AuthorityTestNetworks.ethereum
        )
        let retiredApproval = try consent.resolve(context: context).get()
        guard case .claimed(let freshClaim) = fixture.store.execution.claim(handle: snapshot.handle),
              freshClaim.adoptForExecution() else { return XCTFail("Expected fresh review ownership") }
        let replay = fixture.store.execution.authorize(claim: freshClaim, approval: retiredApproval)
        XCTAssertEqual(replay, .ownershipLost)
        let freshConsent = try XCTUnwrap(review.renewed().acceptAccounts(selection: selection, approvedAt: fixture.now))
        let freshApproval = try freshConsent.resolve(context: context).get()
        guard case .authorized(let permit) = fixture.store.execution.authorize(claim: freshClaim, approval: freshApproval) else {
            return XCTFail("An abandoned attempt requires new consent without poisoning the fresh claim")
        }
        XCTAssertEqual(fixture.store.execution.abandon(permit: permit), .persisted)
    }

    func testRenewedReviewKeepsOldAcceptanceClosedAndUsesFreshConsent() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 42, name: "requestAccounts", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": [:]]
        )
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected account review") }
        let original = ApprovalReview(intent: intent)
        let selection = DappApprovalDecision.AccountSelection(
            accounts: [WalletAccountDescriptor(walletID: "wallet", account: account)], ethereumNetwork: AuthorityTestNetworks.ethereum
        )
        original.invalidate()
        let renewed = original.renewed()
        XCTAssertNil(original.acceptAccounts(selection: selection, approvedAt: fixture.now))
        let first = try XCTUnwrap(renewed.acceptAccounts(selection: selection, approvedAt: fixture.now))
        let next = renewed.renewed()
        XCTAssertNil(renewed.acceptAccounts(selection: selection, approvedAt: fixture.now))
        let second = try XCTUnwrap(next.acceptAccounts(selection: selection, approvedAt: fixture.now))
        XCTAssertNil(next.acceptAccounts(selection: selection, approvedAt: fixture.now))

        let context = ApprovalResolutionContext(
            accounts: catalog.orderedAccounts, selectionNetwork: AuthorityTestNetworks.ethereum
        )
        let firstApproval = try first.resolve(context: context).get()
        let copiedFirst = try first.resolve(context: context).get()
        let secondApproval = try second.resolve(context: context).get()
        XCTAssertTrue(firstApproval.consumeAuthorization())
        XCTAssertFalse(copiedFirst.consumeAuthorization())
        XCTAssertTrue(secondApproval.consumeAuthorization())
        XCTAssertFalse(secondApproval.consumeAuthorization())
    }

    func testMessageConsentChecksCurrentAccountBeforeInvalidDecision() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: account))
        let snapshot = try fixture.enqueue(
            id: 43, name: "signPersonalMessage", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1", "object": ["data": "0x01"]]
        )
        let catalog = processorCatalog(accounts: [account])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected message review") }
        let review = ApprovalReview(intent: intent)
        let consent = try XCTUnwrap(review.acceptMessage(cluster: .devnet, approvedAt: fixture.now))
        guard case .failure(.accountUnavailable) = consent.resolve(
            context: .init(
                accounts: [.init(walletId: "other-wallet", account: account)]
            )
        ) else { return XCTFail("A removed account must take precedence over an invalid cluster") }
        guard case .failure(.invalidDecision) = consent.resolve(
            context: .init(
                accounts: catalog.orderedAccounts
            )
        ) else { return XCTFail("Ethereum message approval must reject a Solana cluster") }

        let validConsent = try XCTUnwrap(review.renewed().acceptMessage(cluster: nil, approvedAt: fixture.now))
        let resolved = try validConsent.resolve(
            context: .init(
                accounts: catalog.orderedAccounts
            )
        ).get()
        guard case .signing(_, .signature(.ethereumPersonalMessage(let data))) = resolved.kind else {
            return XCTFail("Expected the canonical message payload")
        }
        XCTAssertEqual(data, Data([1]))
    }

    func testTransactionConsentChecksCurrentAccountBeforeChangedNetwork() throws {
        let (fixture, action, review) = try processorTransactionReview()
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            action.transaction, reviewedNetwork: action.resolvedNetwork,
            approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        ))
        let consent = try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: fixture.now))
        let changedNetwork = ResolvedEthereumNetwork(
            network: action.chain, source: action.rpcSource == .custom ? .alchemy : .custom
        )
        guard case .failure(.accountUnavailable) = consent.resolve(
            context: .init(
                accounts: [.init(walletId: "other-wallet", account: action.account)],
                transactionNetwork: changedNetwork
            )
        ) else { return XCTFail("A removed account must take precedence over a changed network") }
        guard case .failure(.staleTransaction) = consent.resolve(
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)],
                transactionNetwork: changedNetwork
            )
        ) else { return XCTFail("A changed network must invalidate the accepted transaction") }
    }

    func testApprovalResolverDistinguishesUnavailableCatalogAndKeysFromRemovedAccount() async throws {
        let (fixture, action, review) = try processorTransactionReview()
        let account = WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            action.transaction, reviewedNetwork: action.resolvedNetwork, approvedAccount: account
        ))
        let consent = try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: fixture.now))
        let unavailable = WalletReviewCatalog(
            identity: processorCatalog(accounts: [action.account]).identity,
            orderedAccounts: [], knownAccounts: [account]
        )
        for catalog in [nil, unavailable] {
            var reads = 0
            let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
                reads += 1
                return catalog
            }, networkResolver: { _ in
                XCTFail("Unavailable wallet access must not resolve a transaction route")
                return .missing
            })
            guard case .reviewRequired = result else { return XCTFail("Unavailable data requires fresh review") }
            XCTAssertEqual(reads, 1)
            XCTAssertTrue(consent.authorizationIsAvailable)
        }
        let removed = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            processorCatalog(accounts: [])
        }, networkResolver: { _ in
            XCTFail("A removed account must fail before network resolution")
            return .unavailable
        })
        guard case .immediate(.failure(let error)) = removed else { return XCTFail("A removed account is terminal") }
        XCTAssertEqual(error.code, 4100)
    }

    func testApprovalResolverReadsCurrentNetworkAfterCatalogSuspension() async throws {
        let (fixture, action, review) = try processorTransactionReview()
        let account = WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            action.transaction, reviewedNetwork: action.resolvedNetwork, approvedAccount: account
        ))
        let consent = try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: fixture.now))
        let changedNetwork = ResolvedEthereumNetwork(
            network: action.chain, source: action.rpcSource == .custom ? .alchemy : .custom
        )
        var network = action.resolvedNetwork
        var events = [String]()
        let entered = expectation(description: "catalog read entered")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        let resolution = Task { await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            events.append("catalog")
            if events.count == 1 { entered.fulfill() }
            await release.wait()
            return processorCatalog(accounts: [action.account])
        }, networkResolver: { chainID in
            events.append("network")
            XCTAssertEqual(chainID, action.chain.chainId)
            return .resolved(network)
        }) }
        await fulfillment(of: [entered], timeout: 2)
        network = changedNetwork
        release.resolve(())
        let result = await resolution.value
        guard case .immediate(.failure(let error)) = result else { return XCTFail("Changed route must reject consent") }
        XCTAssertEqual(error.code, 4100)
        XCTAssertEqual(events, ["catalog", "network", "catalog", "network"])

        for lookup in [ApprovalNetworkResolution.unavailable, .repairRequired, .missing, .catalogOwnedButUnavailable] {
            let resolved = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
                processorCatalog(accounts: [action.account])
            }, networkResolver: { _ in lookup })
            switch (lookup, resolved) {
            case (.unavailable, .reviewRequired): break
            case (.repairRequired, .immediate(.failure(let error))):
                XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
                XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)
            case (.missing, .immediate(.failure(let error))),
                 (.catalogOwnedButUnavailable, .immediate(.failure(let error))):
                XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)
            default: XCTFail("Missing routes and unavailable storage need distinct outcomes")
            }
        }
    }

    func testApprovalResolverDiscardsSupersededConsentAfterCatalogSuspension() async throws {
        let (fixture, action, review) = try processorTransactionReview()
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            action.transaction, reviewedNetwork: action.resolvedNetwork,
            approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        ))
        let consent = try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: fixture.now))
        var current = true
        let entered = expectation(description: "catalog read entered")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        let resolution = Task { await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            entered.fulfill()
            await release.wait()
            return nil
        }, networkResolver: { _ in
            XCTFail("Superseded review must not resolve a network")
            return .unavailable
        }, isCurrent: { current }) }
        await fulfillment(of: [entered], timeout: 2)
        current = false
        release.resolve(())
        let result = await resolution.value
        guard case .abandon = result else { return XCTFail("Supersession is not temporary data unavailability") }
        consent.invalidateAuthorization()
        let replay = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            XCTFail("Consumed consent must not load context")
            return nil
        })
        guard case .abandon = replay else { return XCTFail("Consumed consent must not be retried") }
    }

    func testApprovalResolverDisconnectDoesNotRequireItsFormerNetwork() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: account))
        let snapshot = try fixture.enqueue(id: 46, name: "switchAccount", provider: .unknown, body: [:])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: processorCatalog(accounts: [account])
        ) else { return XCTFail("Expected account selection") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAccounts(
            selection: .init(accounts: [], ethereumNetwork: AuthorityTestNetworks.ethereum), approvedAt: fixture.now
        ))
        let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            processorCatalog(accounts: [])
        }, networkResolver: { _ in
            XCTFail("Disconnect must not depend on an old network")
            return .unavailable
        })
        guard case .approved(let resolved) = result,
              case .accountSelection(_, let selection) = resolved.kind else {
            return XCTFail("Expected an approved disconnect")
        }
        XCTAssertTrue(selection.accounts.isEmpty)
        XCTAssertNil(selection.network)
    }

    func testApprovalResolverChainAdditionNeverReadsWalletCatalog() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        var network = approvedEthereumNetwork()
        network.chainId = "0x7ffffffffffffffe"
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any])
        let snapshot = try fixture.enqueue(
            id: 47, name: "addEthereumChain", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": definition]
        )
        guard case .approval(let intent) = await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(
            try XCTUnwrap(snapshot.requestBinding),
            catalog: nil
        ) else { return XCTFail("Expected wallet-independent chain addition") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAddEthereumChain(approvedAt: fixture.now))
        for networkState in [ApprovalNetworkResolution.missing, .repairRequired, .unavailable, .catalogOwnedButUnavailable] {
            let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
                XCTFail("Chain addition must not read or authenticate wallets")
                return nil
            }, networkResolver: { _ in networkState })
            switch (networkState, result) {
            case (.missing, .approved(let resolved)):
                guard case .addEthereumChain = resolved.kind else { return XCTFail("Expected chain addition") }
            case (.repairRequired, .immediate(.failure(let error))):
                XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
                XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)
            case (.unavailable, .reviewRequired): break
            case (.catalogOwnedButUnavailable, .immediate(.failure(let error))):
                XCTAssertEqual(error, .internalError)
            default: XCTFail("Expected approval or fresh review according to network availability")
            }
        }
    }

    func testChainAdditionReadLockContentionRequiresReviewBeforeAuthorization() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let network = approvedEthereumNetwork()
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any])
        let snapshot = try fixture.enqueue(id: 49, name: "addEthereumChain", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": definition])
        let suite = "org.lil.wallet.tests.chain-addition-read-lock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lockURL = root.appendingPathComponent("custom-networks.lock")
        let holder = AuthorityFileLock(fileURL: lockURL)
        let reader = AuthorityFileLock(fileURL: lockURL)
        let cache = CustomNetworkCache(loader: {
            SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults, crossProcessLock: reader)
        })
        let resolver = NetworkResolver(catalog: nil, catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() })
        let processor = requestProcessorForTesting(ethereumNetworkResolver: resolver.approvalResolution)
        guard case .approval(let intent) = await processor.prepare(try XCTUnwrap(snapshot.requestBinding), catalog: nil) else {
            return XCTFail("Expected a new chain review before contention")
        }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAddEthereumChain(approvedAt: fixture.now))
        XCTAssertTrue(try holder.tryAcquire())
        defer { holder.release() }
        let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            XCTFail("Chain addition must not read wallets")
            return nil
        }, networkResolver: resolver.approvalResolution)
        guard case .reviewRequired = result else {
            return XCTFail("A locked network read must not authorize insertion")
        }
        XCTAssertNil(defaults.object(forKey: SharedDefaults.customEthereumNetworksKey))
        holder.release()
        XCTAssertEqual(resolver.approvalResolution(chainId: 64_240), .missing)
        XCTAssertNil(defaults.object(forKey: SharedDefaults.customEthereumNetworksKey))
    }

    func testApprovalResolverKeepsUnavailableCustomDefinitionsRetryable() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let network = approvedEthereumNetwork()
        let resolvedNetwork = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any])
        let snapshot = try fixture.enqueue(
            id: 48, name: "addEthereumChain", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": definition]
        )
        guard case .approval(let intent) = await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: nil
        ) else { return XCTFail("Expected chain addition review") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAddEthereumChain(approvedAt: fixture.now))
        for definitionState in [CustomNetworkInsertionResult.unavailable, .busy, .matching, .conflict, .repairRequired] {
            let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
                XCTFail("Chain addition must not read wallets")
                return nil
            }, networkResolver: { _ in .resolved(resolvedNetwork) }, customDefinitionResult: { _ in definitionState })
            switch (definitionState, result) {
            case (.unavailable, .reviewRequired), (.busy, .reviewRequired):
                XCTAssertTrue(consent.authorizationIsAvailable)
            case (.matching, .approved(let resolved)):
                guard case .addEthereumChain(let action) = resolved.kind else { return XCTFail("Expected reviewed chain") }
                XCTAssertEqual(action.chainToAdd.chainId, network.chainId)
            case (.conflict, .immediate(.failure(let error))):
                XCTAssertEqual(error.message, .localized(.somethingWentWrong))
            case (.repairRequired, .immediate(.failure(let error))):
                XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
            default:
                XCTFail("Definition availability must remain distinct from a terminal conflict")
            }
        }
        let catalogNetwork = try XCTUnwrap(resolvedEthereumNetworkResolution(source: .alchemy).resolvedNetwork)
        let bundled = await resolveApprovalForTesting(consent, refreshWalletCatalog: { nil },
            networkResolver: { _ in .resolved(catalogNetwork) }, customDefinitionResult: { _ in
                XCTFail("Bundled chains must not read custom definitions")
                return .unavailable
            })
        guard case .approved(let approved) = bundled, case .addEthereumChain(let action) = approved.kind else {
            return XCTFail("Expected the existing bundled chain")
        }
        XCTAssertEqual(action.chainToAdd.chainId, network.chainId)
    }

    func testReviewedChainAdditionCannotSwitchToAnUnreviewedFallback() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        var network = approvedEthereumNetwork()
        network.rpcUrls = ["http://fallback.example", "https://reviewed.example", "https://custom.example"]
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any])
        let snapshot = try fixture.enqueue(id: 48, name: "addEthereumChain", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": definition])
        guard case .approval(let intent) = await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: nil
        ), case .addEthereumChain(let action) = intent.action else { return XCTFail("Expected a review") }
        XCTAssertEqual(action.chainToAdd.rpcUrls, ["https://reviewed.example"])
        guard case .claimed(let claim) = fixture.store.execution.claim(handle: snapshot.handle),
              claim.adoptForExecution() else { return XCTFail("Expected a claim") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAddEthereumChain(approvedAt: fixture.now))
        let fallback = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: { nil },
            networkResolver: { _ in .resolved(fallback) }, customDefinitionResult: { _ in .matching })
        guard case .immediate(.failure) = result else { return XCTFail("The reviewed endpoint changed") }

        let interrupted = await resolveApprovalForTesting(consent, refreshWalletCatalog: { nil }, networkResolver: { _ in .unavailable })
        guard case .reviewRequired = interrupted else { return XCTFail("Expected another review") }
        XCTAssertEqual(fixture.store.execution.returnToReview(claim: claim, consent: consent), .persisted)
        guard case .found(let pending) = fixture.store.execution.load(handle: snapshot.handle) else { return XCTFail("Not pending") }
        let binding = try XCTUnwrap(pending.requestBinding)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(fallback) },
            customDefinitionResult: { _ in .matching })
        guard case .immediate(.failure) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("Retry must reject the secondary endpoint")
        }
        XCTAssertNil(ImmediateResolution.ethereumChain(network.chainId).response(
            for: binding.request, networkResolver: { _ in .resolved(fallback) }, customDefinitionResult: { _ in .matching }
        ))
    }

    func testTransactionConsentUsesAcceptedExecutionFields() throws {
        let (fixture, action, review) = try processorTransactionReview()
        var accepted = action.transaction
        accepted.nonce = "0x5"
        accepted.gas = "0xea60"
        accepted.replacePreparedFee(.legacy(gasPrice: 10), provenance: .init(source: .manual, for: .legacy(gasPrice: 10)))
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            accepted, reviewedNetwork: action.resolvedNetwork,
            approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        ))
        let consent = try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: fixture.now))
        let result = consent.resolve(
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)],
                transactionNetwork: action.resolvedNetwork
            )
        )
        guard case .success(let resolved) = result else {
            return XCTFail("Accepted execution fields must remain ready: \(result)")
        }
        guard case .signing(_, .ethereumTransaction(let checked, let network)) = resolved.kind else {
            return XCTFail("Expected the accepted transaction")
        }
        XCTAssertEqual(checked.deadline, execution.deadline)
        let transaction = checked.transaction
        XCTAssertEqual(transaction.nonce, accepted.nonce)
        XCTAssertEqual(transaction.gas, accepted.gas)
        XCTAssertEqual(transaction.preparedFee, accepted.preparedFee)
        XCTAssertEqual(transaction.feeProvenance, accepted.feeProvenance)
        XCTAssertEqual(transaction.currentBaseFeePerGas, accepted.feeBasisBaseFeePerGas)
        XCTAssertEqual(transaction.to, action.transaction.to)
        XCTAssertEqual(transaction.data, action.transaction.data)
        XCTAssertEqual(transaction.feeIntent, action.transaction.feeIntent)
        XCTAssertEqual(network, action.resolvedNetwork)
        guard case .failure(.staleTransaction) = consent.resolve(context: .init(
            accounts: [.init(walletId: action.walletId, account: action.account)]
        )) else { return XCTFail("Final resolution requires the current network") }
    }

    func testSerializedSolanaReviewRetainsRequestCosignatureAtBindingAndResolution() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: key, coin: .solana)
        try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: account))
        let cosigner = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 3, count: 32))
        let message = SolanaMessageFixture.wireMessage(
            requiredSignatures: 2,
            accountKeys: [cosigner.publicKey.rawRepresentation, key.publicKeyData(coin: .solana)],
            bodyAfterBlockhash: Data([0])
        )
        let originalCosignature = try cosigner.signature(for: message)
        let wire = Data([2]) + originalCosignature + Data(repeating: 0, count: 64) + message
        let snapshot = try fixture.enqueue(
            id: 45, name: "signAndSendTransaction", provider: .solana,
            body: ["publicKey": account.address, "object": ["params": [
                "transaction": WalletCrypto.base58Encode(data: wire),
                "options": ["cluster": "devnet", "maxRetries": 3]
            ]]]
        )
        guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: processorCatalog(accounts: [account])
        ),
              case .approveMessage(let action) = actionIntent.action,
              case .solanaSerializedBroadcast = action.payload else {
            return XCTFail("Expected serialized Solana review")
        }
        let review = ApprovalReview(intent: actionIntent)
        let consent = try XCTUnwrap(review.acceptMessage(cluster: .testnet, approvedAt: fixture.now))
        let resolved = try consent.resolve(
            context: .init(
                accounts: processorCatalog(accounts: [account]).orderedAccounts
            )
        ).get()
        guard case .signing(_, .solanaSerializedBroadcast(let transaction, let retainedOptions, let cluster, _)) = resolved.kind else {
            return XCTFail("Expected serialized Solana signing payload")
        }
        let signed = try XCTUnwrap(SolanaSigner.signedTransactionForSignAndSend(
            preparedSerializedTransaction: transaction, privateKey: key
        ))
        let bytes = try XCTUnwrap(Data(base64Encoded: signed))
        XCTAssertEqual(bytes.subdata(in: 1..<65), originalCosignature)
        XCTAssertEqual(bytes.subdata(in: 129..<bytes.count), message)
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key.publicKeyData(coin: .solana))
        XCTAssertTrue(publicKey.isValidSignature(bytes.subdata(in: 65..<129), for: message))
        XCTAssertEqual(cluster, .testnet)
        XCTAssertEqual(retainedOptions.clusterHint, .devnet)
        XCTAssertEqual(retainedOptions.maxRetries, 3)
    }

    private func processorTransactionReview() throws -> (ApprovedExecutionTestFixture, SendTransactionAction, ApprovalReview) {
        let fixture = try ApprovedExecutionTestFixture(now: Date(timeIntervalSince1970: 1_700_000_000))
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: account))
        let snapshot = try fixture.enqueue(
            id: 44, name: "signTransaction", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1", "object": [
                "from": account.address, "to": "0x0000000000000000000000000000000000000002",
                "value": "0x1", "data": "0x", "nonce": "0x0", "gas": "0xea60", "gasPrice": "0x1"
            ]]
        )
        guard case .approval(let preparedIntent) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding:
            try XCTUnwrap(snapshot.requestBinding), catalog: processorCatalog(accounts: [account])
        ),
              case .approveTransaction(let prepared) = preparedIntent.action else { throw CocoaError(.coderInvalidValue) }
        var transaction = prepared.transaction
        transaction.nonce = "0x0"
        transaction.estimatedGasLimit = "0x5208"
        transaction.currentBaseFeePerGas = 1
        transaction.replacePreparedFee(.legacy(gasPrice: 2), provenance: .init(gasPrice: .dapp))
        let action = SendTransactionAction(
            transaction: transaction, resolvedNetwork: prepared.resolvedNetwork,
            walletId: prepared.walletId, account: prepared.account
        )
        let review = ApprovalReview(intent: preparedIntent)
        return (fixture, action, review)
    }

    func testFactoryUsesStoredCanonicalSigningTransactionAndNetworkPayloads() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: account))
        let messageParameters = NSMutableDictionary(dictionary: ["data": "0x01"])
        let messageSnapshot = try fixture.enqueue(
            id: 51, name: "signPersonalMessage", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1", "object": messageParameters]
        )
        messageParameters["data"] = "0x02"
        guard case .approval(let messageIntent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(messageSnapshot.requestBinding), catalog: catalog
        ), case .approveMessage(let message) = messageIntent.action,
           case .signature(.ethereumPersonalMessage(let data)) = message.payload else {
            return XCTFail("Expected a canonical message review")
        }
        XCTAssertEqual(data, Data([1]))

        let transactionParameters = NSMutableDictionary(dictionary: [
            "from": account.address, "to": "0x0000000000000000000000000000000000000002",
            "value": "0x1", "data": "0x", "nonce": "0x0", "gas": "0x5208", "gasPrice": "0x1"
        ])
        let transactionSnapshot = try fixture.enqueue(
            id: 52, name: "signTransaction", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1", "object": transactionParameters]
        )
        transactionParameters["to"] = "0x0000000000000000000000000000000000000003"
        transactionParameters["data"] = "0x1234"
        guard case .approval(let transactionIntent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(transactionSnapshot.requestBinding), catalog: catalog
        ), case .approveTransaction(let transaction) = transactionIntent.action else {
            return XCTFail("Expected a canonical transaction review")
        }
        XCTAssertEqual(transaction.transaction.to, "0x0000000000000000000000000000000000000002")
        XCTAssertEqual(transaction.transaction.data, "0x")

        var network = approvedEthereumNetwork()
        network.chainId = "0x7ffffffffffffffe"
        let definition = NSMutableDictionary(dictionary: try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any]
        ))
        let networkSnapshot = try fixture.enqueue(
            id: 53, name: "addEthereumChain", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1", "object": definition]
        )
        definition["rpcUrls"] = ["https://different.example/rpc"]
        guard case .approval(let networkIntent) = await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(
            try XCTUnwrap(networkSnapshot.requestBinding), catalog: catalog
        ), case .addEthereumChain(let addition) = networkIntent.action else {
            return XCTFail("Expected a canonical network review")
        }
        XCTAssertEqual(addition.chainToAdd.rpcUrls, network.rpcUrls)
    }

    func testSignedCompletionsStayBoundToTheirExecution() async throws {
        for coin in [WalletCoin.ethereum, .solana] {
            let (request, approval) = try processorMessageApproval(coin: coin, batch: coin == .solana)
            let permit = try processorPermit(request: request, approval: approval)
            defer { permit.releaseLease() }
            XCTAssertTrue(permit.consumeExecution())
            guard case .response(let completion) = try await walletSigningOutputForTesting(permit: permit) else {
                return XCTFail("Expected an operation-bound signature response")
            }
            let response = try XCTUnwrap(completion.response(for: permit))
            let other = try processorPermit(request: request, approval: approval)
            defer { other.releaseLease() }
            XCTAssertTrue(other.consumeExecution())
            XCTAssertNil(completion.response(for: other))
            XCTAssertEqual(completion.executionID, permit.executionID)
            if coin == .solana {
                XCTAssertEqual((response.json(messages: .testingEnglish)["result"] as? [String])?.count, 3)
            }
        }
    }

    func testSigningResolvesExactAuthorizedWalletAmongDuplicateAddresses() async throws {
        for coin in [WalletCoin.ethereum, .solana] {
            let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
            let account = processorAccount(privateKey: key, coin: coin)
            var request = try coin == .ethereum
                ? ethereumRequest(method: "signPersonalMessage", address: account.address, parameters: ["data": "0x01"])
                : solanaRequest(method: "signMessage", publicKey: account.address, parameters: ["message": "01"])
            let descriptor = WalletAccountDescriptor(walletID: "second", account: account)
            request.authorizedAccount = descriptor
            let catalog = WalletReviewCatalog(
                identity: WalletCatalogIdentity(generation: UUID(), catalogData: Data("duplicate accounts".utf8)),
                orderedAccounts: [
                    SpecificWalletAccount(walletId: "first", account: account),
                    SpecificWalletAccount(walletId: "second", account: account),
                ]
            )
            guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: catalog),
              case .approveMessage(let action) = actionIntent.action else {
                return XCTFail("Expected the exact authorized account")
            }
            XCTAssertEqual(action.walletId, "second")
            let disconnected = try ApprovedExecutionTestFixture()
            let origin = "https://example.com"
            guard case .snapshot(let authority) = disconnected.store.configurationSnapshot(
                configurationKey: origin, profileIdentifier: nil
            ) else { return XCTFail("Expected disconnected authority") }
            let raw: [String: Any] = [
                "id": request.id, "name": request.name, "provider": request.provider.rawValue,
                "host": request.host, "configurationKey": origin,
                "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "admissionDeadline": Int(disconnected.now.addingTimeInterval(150).timeIntervalSince1970 * 1_000),
                "workflowVersion": ExtensionBridge.workflowVersion,
                "authority": authority.version.json, "body": requestBodyForTesting(request),
            ]
            let unowned = try XCTUnwrap(SafariRequest(json: raw))
            guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(request: unowned, rawObject: raw, responseOwner: testDocumentResponseOwner),
                  case .unauthorized = disconnected.store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil) else {
                return XCTFail("An address match must not substitute for a native grant")
            }
        }
    }

    func testPreparationDistinguishesAbsentAndEmptyCatalogs() async throws {
        let publicKey = "11111111111111111111111111111111"
        let requests = try [
            ethereumRequest(method: "requestAccounts"),
            solanaRequest(method: "connect", publicKey: ""),
            solanaRequest(method: "signMessage", publicKey: publicKey,
                parameters: ["message": "reviewed", "messageEncoding": "utf8"]),
            solanaRequest(method: "signAllTransactions", publicKey: publicKey,
                parameters: ["messages": ["not-base58!"]]),
        ]
        let processor = requestProcessorForTesting()
        for request in requests {
            let binding = try requestBindingForTesting(request)
            guard case .needsCatalog = await processor.prepare(binding, catalog: nil) else {
                return XCTFail("Expected a catalog requirement for \(request.id)")
            }
            if case .needsCatalog = await processor.prepare(binding, catalog: processorCatalog(accounts: [])) {
                XCTFail("An empty catalog must resolve the requirement")
            }
        }
        let malformed = try solanaRequest(method: "signAllTransactions", publicKey: publicKey)
        guard case .immediate = await processor.prepare(try requestBindingForTesting(malformed), catalog: nil) else {
            return XCTFail("Missing batch payload must fail without reading wallets")
        }
    }

    func testAlreadyGrantedConnectReturnsNativeAccountWithoutAnotherApproval() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            var request = try coin == .ethereum
                ? ethereumRequest(method: "requestAccounts")
                : solanaRequest(method: "connect", publicKey: "")
            request.authorizedAccount = WalletAccountDescriptor(walletID: "wallet", account: account)
            guard case .immediate(let responseResolution) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
                return XCTFail("Existing native grants must not prompt again")
            }
            let response = try XCTUnwrap(responseResolution.response(for: request))
            XCTAssertNil(response.mutation)
            XCTAssertTrue(response.approvedAccounts.isEmpty)
            if coin == .ethereum {
                XCTAssertEqual(response.json(messages: .testingEnglish)["result"] as? [String], [account.address.lowercased()])
            } else {
                XCTAssertEqual((response.json(messages: .testingEnglish)["result"] as? [String: String])?["publicKey"], account.address)
            }
        }
    }

    func testTrustedSolanaConnectUsesNativeGrantWithoutApproval() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: key, coin: .solana)
        var request = try solanaRequest(method: "connect", publicKey: account.address, parameters: ["onlyIfTrusted": true])
        request.authorizedAccount = WalletAccountDescriptor(walletID: "wallet", account: account)
        guard case .immediate(let responseResolution) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
            return XCTFail("Trusted connect must not present an approval")
        }
        let response = try XCTUnwrap(responseResolution.response(for: request))
        XCTAssertEqual((response.json(messages: .testingEnglish)["result"] as? [String: String])?["publicKey"], account.address)
        request.authorizedAccount = nil
        guard case .immediate(let deniedResolution) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
            return XCTFail("An absent grant must not present an approval")
        }
        let denied = try XCTUnwrap(deniedResolution.response(for: request))
        XCTAssertEqual((denied.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    func testPreparedMessageKeepsReviewedPayloadAndUsesExplicitSigner() async throws {
        let privateKey = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: privateKey, coin: .ethereum)
        let request = try ethereumRequest(
            method: "signPersonalMessage",
            address: account.address,
            parameters: ["data": "0x7265766965776564"]
        )
        let reviewCatalog = processorCatalog(accounts: [account])
        let preparation = await requestProcessorForTesting().prepare(
            try requestBindingForTesting(request),
            catalog: reviewCatalog
        )
        guard case .approval(let actionIntent) = preparation,
              case .approveMessage(let action) = actionIntent.action,
              case .signature(.ethereumPersonalMessage(let data)) = action.payload else {
            return XCTFail("Expected prepared personal-message bytes")
        }
        XCTAssertEqual(data, Data("reviewed".utf8))
        XCTAssertEqual(action.meta, "reviewed")

        let signer = ProcessorWalletSigner(privateKey: privateKey)
        let (permit, result) = try await executeProcessor(
            request: request,
            approval: try DappApprovalValidator.resolve(
                action: .approveMessage(action),
                decision: .message(.init(approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account), solanaCluster: nil)),
                context: .init(
                    accounts: [.init(walletId: action.walletId, account: action.account)]
                )
            ).get(),
            signer: signer
        )
        guard case .completed(let completion) = result else {
            return XCTFail("Message signing must not broadcast")
        }
        let response = try XCTUnwrap(completion.response(for: permit))
        XCTAssertEqual(
            response.json(messages: .testingEnglish)["result"] as? String,
            try EthereumSigner.signPersonalMessage(data: Data("reviewed".utf8), privateKey: privateKey)
        )
        XCTAssertEqual(signer.signCalls, 1)
        guard case .rollback = await requestProcessorForTesting().execute(permit: permit, signer: signer) else {
            return XCTFail("An approved execution cannot invoke the signer twice")
        }
        XCTAssertEqual(signer.signCalls, 1)
    }

    func testAccountSelectionExecutionUsesExactReviewedDerivationPath() async throws {
        let privateKey = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: privateKey, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        let request = try ethereumRequest(method: "requestAccounts", address: account.address)
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: catalog)
        else { return XCTFail("Expected account selection") }
        for path in [account.derivationPath, "m/44'/60'/0'/0/9"] {
            let decision = DappApprovalDecision.accountSelection(.init(
                accounts: [.init(
                    walletID: "wallet",
                    coin: .ethereum,
                    normalizedAddress: account.address.lowercased(),
                    derivationPath: path
                )],
                ethereumNetwork: AuthorityTestNetworks.ethereum
            ))
            let resolved = DappApprovalValidator.resolve(
                action: intent.action,
                decision: decision,
                context: .init(
                    accounts: catalog.orderedAccounts,
                    selectionNetwork: AuthorityTestNetworks.ethereum
                )
            )
            if path == account.derivationPath {
                let (permit, result) = try await executeProcessor(
                    request: request, approval: try resolved.get(), signer: nil
                )
                guard case .completed(let completion) = result else {
                    return XCTFail("Account selection must not broadcast")
                }
                let response = try XCTUnwrap(completion.response(for: permit))
                XCTAssertEqual(response.json(messages: .testingEnglish)["result"] as? [String], [account.address])
                XCTAssertNotNil(response.mutation)
            } else {
                guard case .failure(.invalidDecision) = resolved else {
                    return XCTFail("A different derivation path must fail validation")
                }
            }
        }
    }

    func testSolanaPreparedBroadcastRequiresExplicitClusterAndDoesNotSend() async throws {
        let privateKey = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: privateKey, coin: .solana)
        let catalog = processorCatalog(accounts: [account])
        let message = SolanaMessageFixture.wireMessage(
            accountKeys: [privateKey.publicKeyData(coin: .solana)],
            bodyAfterBlockhash: Data([0])
        )
        let request = try solanaRequest(
            method: "signAndSendTransaction",
            publicKey: account.address,
            parameters: [
                "message": WalletCrypto.base58Encode(data: message),
                "options": ["cluster": "devnet"],
            ]
        )
        guard case .approval(let actionIntent) =
                await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: catalog),
              case .approveMessage(let action) = actionIntent.action else {
            return XCTFail("Expected prepared Solana broadcast")
        }
        XCTAssertEqual(action.solanaClusterOptions?.suggestedCluster, .devnet)
        guard case .failure(.invalidDecision) = DappApprovalValidator.resolve(
            action: .approveMessage(action),
            decision: .message(.init(approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account), solanaCluster: nil)),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)]
            )
        ) else { return XCTFail("A missing cluster must fail validation") }

        guard case .solanaLegacyBroadcast(let preparedTransaction, _) = action.payload else {
            return XCTFail("Expected a legacy broadcast payload")
        }
        XCTAssertEqual(preparedTransaction.preparedMessage.messageData, message)
        let signer = ProcessorWalletSigner(privateKey: privateKey)
        let (permit, result) = try await executeProcessor(
            request: request,
            approval: try DappApprovalValidator.resolve(
                action: .approveMessage(action),
                decision: .message(.init(approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account), solanaCluster: .testnet)),
                context: .init(
                    accounts: [.init(walletId: action.walletId, account: action.account)]
                )
            ).get(),
            signer: signer
        )
        guard case .broadcast(let broadcast) = result else {
            return XCTFail("Execution must return a broadcast for the durable executor")
        }
        let signature = try XCTUnwrap(
            ((try XCTUnwrap(broadcast.recoveryCompletion(for: permit)?.response(for: permit)).json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"] as? String
        )
        let signatureData = try XCTUnwrap(WalletCrypto.base58Decode(string: signature))
        let publicKey = try Curve25519.Signing.PublicKey(
            rawRepresentation: privateKey.publicKeyData(coin: .solana)
        )
        XCTAssertTrue(publicKey.isValidSignature(signatureData, for: message))
        XCTAssertEqual(action.solanaClusterOptions?.suggestedCluster, .devnet)
        XCTAssertEqual(signer.signCalls, 1)
    }

    func testBroadcastDispatchUsesApprovedSolanaSettingsAndRunsOnce() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: key, coin: .solana)
        let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
        let message = SolanaMessageFixture.wireMessage(
            accountKeys: [key.publicKeyData(coin: .solana)], bodyAfterBlockhash: Data([0])
        )
        let rawOptions: [String: Any] = [
            "cluster": "devnet", "maxRetries": 4, "minContextSlot": 42,
            "preflightCommitment": "confirmed", "commitment": "finalized",
        ]
        let expectedOptions = try SolanaSigner.preparedSendOptions(from: rawOptions).get()
        for serialized in [false, true] {
            let fixture = try ApprovedExecutionTestFixture()
            try fixture.establishGrant(descriptor)
            let payload = serialized ? Data([1]) + Data(repeating: 0, count: 64) + message : message
            let snapshot = try fixture.enqueue(
                id: 2, name: "signAndSendTransaction", provider: .solana,
                body: ["publicKey": account.address, "object": ["params": [
                    serialized ? "transaction" : "message": WalletCrypto.base58Encode(data: payload),
                    "options": rawOptions,
                ]]]
            )
            guard case .approval(let intent) = await requestProcessorForTesting().prepare(
                try XCTUnwrap(snapshot.requestBinding), catalog: processorCatalog(accounts: [account])
            ), case .approveMessage(let action) = intent.action else {
                return XCTFail("Expected a prepared Solana broadcast")
            }
            let permit = try fixture.authorize(
                snapshot: snapshot, action: .approveMessage(action),
                decision: .message(.init(approvedAccount: descriptor, solanaCluster: .testnet))
            )
            defer { permit.releaseLease() }
            XCTAssertTrue(permit.consumeExecution())
            guard case .broadcast(let checkpointed) = try await walletSigningOutputForTesting(permit: permit, privateKey: key) else {
                return XCTFail("Expected a validated signed broadcast")
            }
            guard case .solana(let validatedBytes, let validatedSignature, _, _, _) = checkpointed.transaction else {
                return XCTFail("Expected a Solana broadcast")
            }
            let signatureBytes = try XCTUnwrap(WalletCrypto.base58Decode(string: validatedSignature))
            let transactionBytes = try XCTUnwrap(Data(base64Encoded: validatedBytes))
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key.publicKeyData(coin: .solana))
            XCTAssertTrue(publicKey.isValidSignature(signatureBytes, for: message))
            XCTAssertEqual(transactionBytes, Data([1]) + signatureBytes + message)
            XCTAssertEqual(SolanaSigner.transactionSignature(signedTransaction: validatedBytes), validatedSignature)
            let copy = checkpointed
            XCTAssertTrue(copy.hasSameIdentity(as: checkpointed))
            let unrelated = try processorPermit(request: permit.request, approval: permit.approval.kind)
            defer { unrelated.releaseLease() }
            XCTAssertNil(checkpointed.recoveryCompletion(for: unrelated))
            let substitutedResult = await requestProcessorForTesting().execute(
                permit: unrelated,
                signer: ProcessorWalletSigner(result: .success(.broadcast(checkpointed)))
            )
            guard case .completed(let rejected) = substitutedResult else {
                return XCTFail("A signed broadcast cannot be applied to another execution")
            }
            let rejection = try XCTUnwrap(rejected.response(for: unrelated))
            XCTAssertEqual((rejection.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32603)
            let otherPermit = try processorPermit(request: permit.request, approval: permit.approval.kind)
            defer { otherPermit.releaseLease() }
            XCTAssertTrue(otherPermit.consumeExecution())
            guard case .broadcast(let other) = try await walletSigningOutputForTesting(permit: otherPermit, privateKey: key) else {
                return XCTFail("Expected a broadcast bound to the other execution")
            }
            XCTAssertFalse(other.hasSameIdentity(as: checkpointed))
            guard case .prepared(let dispatch) = fixture.store.execution.prepareBroadcast(permit: permit, broadcast: checkpointed) else {
                return XCTFail("Expected a durable broadcast checkpoint")
            }
            let sender = ProcessorBroadcastSender()
            let substituted = await other.dispatch(using: dispatch, broadcaster: sender)
            XCTAssertNil(substituted)
            XCTAssertEqual(sender.sends, 0)
            let completed = await copy.dispatch(using: dispatch, broadcaster: sender)
            XCTAssertEqual(try XCTUnwrap(completed?.response(for: permit)).json(messages: .testingEnglish)["result"] as? String, validatedSignature)
            let sent = try XCTUnwrap(sender.solanaSettings)
            XCTAssertEqual(sent.cluster, .testnet)
            XCTAssertEqual(sent.options.clusterHint, .devnet)
            XCTAssertEqual(sent.options.rpcOptions as NSDictionary, expectedOptions.rpcOptions as NSDictionary)
            XCTAssertEqual(sent.options.confirmationCommitment, .finalized)
            let duplicate = await checkpointed.dispatch(using: dispatch, broadcaster: sender)
            XCTAssertNil(duplicate)
            XCTAssertEqual(sender.sends, 1)
        }
    }

    func testUnavailableSigningAuthorizationRollsBackForBothProviders() async throws {
        for coin in [WalletCoin.ethereum, .solana] {
            let (request, approval) = try processorMessageApproval(coin: coin)
            let unavailable = ProcessorWalletSigner(result: .failure(.authorizationUnavailable))
            for signer in [nil, unavailable] as [ProcessorWalletSigner?] {
                let (permit, result) = try await executeProcessor(
                    request: request, approval: approval, signer: signer
                )
                guard case .rollback = result else {
                    return XCTFail("Unavailable authorization must return to approval")
                }
                guard case .rollback = await requestProcessorForTesting().execute(permit: permit, signer: signer) else {
                    return XCTFail("A consumed permit cannot retry signing")
                }
            }
            XCTAssertEqual(unavailable.signCalls, 1)
        }
    }

    func testProcessorRejectsSigningOutputsFromAnotherExecution() async throws {
        for coin in [WalletCoin.ethereum, .solana] {
            for batch in [false, true] where coin == .solana || !batch {
                let (request, approval) = try processorMessageApproval(coin: coin, batch: batch)
                let original = try processorPermit(request: request, approval: approval)
                defer { original.releaseLease() }
                XCTAssertTrue(original.consumeExecution())
                let output = try await walletSigningOutputForTesting(permit: original)
                let signer = ProcessorWalletSigner(result: .success(output))
                let (permit, result) = try await executeProcessor(request: request, approval: approval, signer: signer)
                defer { permit.releaseLease() }
                guard case .completed(let completion) = result else {
                    return XCTFail("A result from another execution must produce a terminal failure")
                }
                let response = try XCTUnwrap(completion.response(for: permit))
                XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32603)
                XCTAssertNil(response.json(messages: .testingEnglish)["result"])
                XCTAssertTrue(response.approvalCommitted)
                XCTAssertEqual(signer.signCalls, 1)
            }
        }
    }

    func testReleasedPermitDiscardsSuspendedSigningResultForBothProviders() async throws {
        for coin in [WalletCoin.ethereum, .solana] {
            let (request, approval) = try processorMessageApproval(coin: coin)
            let permit = try processorPermit(request: request, approval: approval)
            let signer = ProcessorWalletSigner()
            signer.permit = permit
            let started = expectation(description: "signer suspended")
            let release = TestGate<Void>()
            defer { release.resolve(()) }
            signer.beforeResult = {
                started.fulfill()
                await release.wait()
            }
            let task = Task { await requestProcessorForTesting().execute(permit: permit, signer: signer) }
            await fulfillment(of: [started], timeout: 1)
            permit.releaseLease()
            release.resolve(())
            guard case .rollback = await task.value else {
                return XCTFail("A released permit must discard a late signature")
            }
            XCTAssertEqual(signer.signCalls, 1)
        }
    }

    func testSignerFailuresKeepProviderErrorCodes() async throws {
        let cases: [(WalletCoin, WalletSigningFailure, Int, String)] = [
            (.ethereum, .failedToSign, ProviderResponseError.internalErrorCode, AuthorityMessages.testingEnglish[.failedToSign]),
            (.ethereum, .invalidTransaction, ProviderResponseError.internalErrorCode, AuthorityMessages.testingEnglish[.somethingWentWrong]),
            (.solana, .failedToSign, ProviderResponseError.internalErrorCode, AuthorityMessages.testingEnglish[.failedToSign]),
            (.solana, .invalidTransaction, 4200, AuthorityMessages.testingEnglish[.somethingWentWrong]),
        ]
        for (coin, failure, code, message) in cases {
            let (request, approval) = try processorMessageApproval(coin: coin)
            let signer = ProcessorWalletSigner(result: .failure(failure))
            let (permit, result) = try await executeProcessor(
                request: request, approval: approval, signer: signer
            )
            guard case .completed(let completion) = result else {
                return XCTFail("Signing failures must produce terminal provider errors")
            }
            let response = try XCTUnwrap(completion.response(for: permit))
            let error = try XCTUnwrap(response.json(messages: .testingEnglish)["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, code)
            XCTAssertEqual(error["message"] as? String, message)
            XCTAssertNil(error["data"])
            XCTAssertNil(response.json(messages: .testingEnglish)["result"])
            XCTAssertTrue(response.approvalCommitted)
            XCTAssertEqual(signer.signCalls, 1)
        }
    }

    func testSolanaPreparationPreservesInvalidSendOptionsError() async throws {
        let privateKey = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: privateKey, coin: .solana)
        let message = SolanaMessageFixture.wireMessage(
            accountKeys: [privateKey.publicKeyData(coin: .solana)],
            bodyAfterBlockhash: Data([0])
        )
        let request = try solanaRequest(
            method: "signAndSendTransaction",
            publicKey: account.address,
            parameters: [
                "message": WalletCrypto.base58Encode(data: message),
                "options": ["skipPreflight": true],
            ]
        )
        guard case .immediate(let responseResolution) = await requestProcessorForTesting().prepare(
            try requestBindingForTesting(request), catalog: processorCatalog(accounts: [account])
        ) else { return XCTFail("Invalid send options must fail before approval") }
        let response = try XCTUnwrap(responseResolution.response(for: request))
        let error = try XCTUnwrap(response.json(messages: .testingEnglish)["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, 4200)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.unsupportedSolanaSendOptions])
        XCTAssertNil(error["data"])
        XCTAssertNil(response.json(messages: .testingEnglish)["result"])
    }

    func testSolanaPreparationPreservesMissingPayloadAndAuthorizationErrorOrder() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let account = processorAccount(privateKey: key, coin: .solana)
        let cases: [(String, [String: Any], Int)] = [
            ("signAllTransactions", [:], 4200),
            ("signAllTransactions", ["messages": ["not-base58!"]], 4100),
            ("signMessage", ["message": "not-hex", "messageEncoding": "hex"], 4100),
            ("signAndSendTransaction", ["message": "not-base58!", "options": ["skipPreflight": true]], 4100),
        ]
        for (method, parameters, expectedCode) in cases {
            var request = try solanaRequest(method: method, publicKey: account.address, parameters: parameters)
            request.authorizedAccount = nil
            guard case .solana(let body) = request.body else { return XCTFail("Expected a Solana request") }
            guard case .immediate(let resolution) = SolanaDappRequestProcessor.prepare(
                request: request, body: body, catalog: processorCatalog(accounts: [account]),
                endpoints: AuthorityTestSolanaEndpoints(), labels: .english
            ) else { return XCTFail("Unapproved or malformed requests must not reach review") }
            let response = try XCTUnwrap(resolution.response(for: request))
            XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, expectedCode)
            XCTAssertEqual(response.authorizationFailure, expectedCode == 4100)
            if expectedCode == 4100 {
                XCTAssertEqual(response.mutation, .revokeSolana(account.address))
            } else {
                XCTAssertNil(response.mutation)
            }
        }
    }

    func testSolanaTypedSignerOutputsPreserveSignatureOrder() async throws {
        let (request, approval) = try processorMessageApproval(coin: .solana)
        let singleSigner = ProcessorWalletSigner()
        let (singlePermit, singleResult) = try await executeProcessor(
            request: request, approval: approval, signer: singleSigner
        )
        guard case .completed(let singleCompletion) = singleResult else {
            return XCTFail("A signature must produce a response")
        }
        let singleResponse = try XCTUnwrap(singleCompletion.response(for: singlePermit))
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key.publicKeyData(coin: .solana))
        let singleSignature = try XCTUnwrap(singleResponse.json(messages: .testingEnglish)["result"] as? String)
        let singleSignatureBytes = try XCTUnwrap(WalletCrypto.base58Decode(string: singleSignature))
        XCTAssertTrue(publicKey.isValidSignature(singleSignatureBytes, for: Data("reviewed".utf8)))

        let batchSigner = ProcessorWalletSigner()
        let (batchRequest, batchApproval) = try processorMessageApproval(coin: .solana, batch: true)
        let (batchPermit, batchResult) = try await executeProcessor(
            request: batchRequest, approval: batchApproval, signer: batchSigner
        )
        guard case .completed(let batchCompletion) = batchResult else {
            return XCTFail("A batch must produce a response")
        }
        let batchResponse = try XCTUnwrap(batchCompletion.response(for: batchPermit))
        guard case .signing(_, .signature(.solanaTransactions(let transactions))) = batchApproval else {
            return XCTFail("Expected approved Solana transaction messages")
        }
        let signatures = try XCTUnwrap(batchResponse.json(messages: .testingEnglish)["result"] as? [String])
        XCTAssertEqual(signatures.count, transactions.count)
        XCTAssertEqual(Set(signatures).count, signatures.count)
        for (signature, transaction) in zip(signatures, transactions) {
            let bytes = try XCTUnwrap(WalletCrypto.base58Decode(string: signature))
            XCTAssertTrue(publicKey.isValidSignature(bytes, for: transaction.messageData))
        }
        XCTAssertEqual(singleSigner.signCalls, 1)
        XCTAssertEqual(batchSigner.signCalls, 1)
    }

    private func processorMessageApproval(
        coin: WalletCoin,
        batch: Bool = false
    ) throws -> (SafariRequest, ResolvedDappApproval.Kind) {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: coin)
        let request: SafariRequest
        if coin == .ethereum {
            request = try ethereumRequest(
                method: "signPersonalMessage",
                address: account.address,
                parameters: ["data": "0x7265766965776564"]
            )
        } else if batch {
            let messages = (1...3).map { seed in
                WalletCrypto.base58Encode(data: SolanaMessageFixture.wireMessage(
                    accountKeys: [key.publicKeyData(coin: .solana)],
                    blockhashSeed: UInt8(seed), bodyAfterBlockhash: Data([0])
                ))
            }
            request = try solanaRequest(
                method: "signAllTransactions", publicKey: account.address,
                parameters: ["messages": messages]
            )
        } else {
            request = try solanaRequest(
                method: "signMessage", publicKey: account.address,
                parameters: ["message": "reviewed", "messageEncoding": "utf8"]
            )
        }
        guard case .approval(let actionIntent) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding:
            try requestBindingForTesting(request), catalog: processorCatalog(accounts: [account])
        ),
              case .approveMessage(let action) = actionIntent.action else {
            throw NSError(domain: "DappRequestProcessorTests", code: 1)
        }
        return (request, try DappApprovalValidator.resolve(
            action: .approveMessage(action),
            decision: .message(.init(
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: account),
                solanaCluster: nil
            )),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)]
            )
        ).get())
    }

    func testApprovalSelectionNormalizesEthereumButPreservesSolanaCase() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let catalog = [SpecificWalletAccount(walletId: "wallet", account: account)]
            let action = SelectAccountAction(
                coinType: coin,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: AuthorityTestNetworks.ethereum
            )
            for address in [account.address, account.address.uppercased()] {
                let result = DappApprovalValidator.resolveSelection(
                    action: action,
                    selection: .init(accounts: [.init(
                        walletID: "wallet",
                        coin: coin,
                        normalizedAddress: coin.normalizedAddress(address),
                        derivationPath: account.derivationPath
                    )], ethereumNetwork: nil),
                    accounts: catalog,
                    network: action.network
                )
                if coin == .ethereum || address == account.address {
                    XCTAssertEqual(result?.accounts, catalog)
                } else {
                    XCTAssertNil(result)
                }
            }
        }
    }

    func testApprovalSelectionRejectsAmbiguousOrMismatchedIdentityWithoutKeys() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let action = SelectAccountAction(
            coinType: .ethereum,
            selectedAccounts: [],
            initiallyConnectedProviders: [],
            network: AuthorityTestNetworks.ethereum
        )
        let identity = WalletAccountDescriptor(walletID: "wallet", account: account)
        let invalidIdentities: [WalletAccountDescriptor] = [
            .init(walletID: "other", coin: .ethereum, normalizedAddress: identity.normalizedAddress,
                  derivationPath: account.derivationPath),
            .init(walletID: "wallet", coin: .ethereum,
                  normalizedAddress: "0x0000000000000000000000000000000000000000",
                  derivationPath: account.derivationPath),
            .init(walletID: "wallet", coin: .solana, normalizedAddress: identity.normalizedAddress,
                  derivationPath: account.derivationPath),
            .init(walletID: "wallet", coin: .ethereum, normalizedAddress: identity.normalizedAddress,
                  derivationPath: "m/44'/60'/0'/0/9"),
        ]
        let cases = invalidIdentities.map { ([$0], [account]) } + [
            ([identity, identity], [account]),
            ([identity], [account, account]),
            ([identity], []),
        ]
        for (identities, accounts) in cases {
            let catalog = processorCatalog(accounts: accounts)
            guard case .failure(.invalidDecision) = DappApprovalValidator.resolve(
                action: .selectAccount(action),
                decision: .accountSelection(.init(accounts: identities, ethereumNetwork: nil)),
                context: .init(
                    accounts: catalog.orderedAccounts,
                    selectionNetwork: action.network
                )
            ) else { return XCTFail("Invalid selections must fail validation") }
        }
    }

    func testApprovalSelectionRequiresAResolvedNetworkOnlyForEthereumAccounts() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let catalog = [SpecificWalletAccount(walletId: "wallet", account: account)]
            let identity = WalletAccountDescriptor(walletID: "wallet", account: account)
            for fallback in [nil, AuthorityTestNetworks.ethereum] as [EthereumNetwork?] {
                let action = SelectAccountAction(
                    coinType: nil, selectedAccounts: [],
                    initiallyConnectedProviders: [.ethereum], network: fallback
                )
                for explicit in [nil, AuthorityTestNetworks.ethereum] {
                    let result = DappApprovalValidator.resolveSelection(
                        action: action,
                        selection: .init(accounts: [identity], ethereumNetwork: explicit),
                        accounts: catalog,
                        network: nil
                    )
                    XCTAssertEqual(result != nil, coin == .solana)
                    XCTAssertNotNil(DappApprovalValidator.resolveSelection(
                        action: action,
                        selection: .init(accounts: [], ethereumNetwork: explicit),
                        accounts: catalog,
                        network: nil
                    ))
                }
            }
        }
        XCTAssertNil(DappApprovalValidator.resolveSelection(
            action: .init(coinType: nil, selectedAccounts: [],
                          initiallyConnectedProviders: [], network: nil),
            selection: .init(accounts: [], ethereumNetwork: nil),
            accounts: [], network: nil
        ))
    }

    func testInvalidMessageDecisionsFailValidation() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let action = SignMessageAction(
                subject: coin == .ethereum ? .signPersonalMessage : .signMessage,
                walletId: "wallet", account: account, meta: "reviewed",
                payload: coin == .ethereum ? .signature(.ethereumPersonalMessage(Data())) : .signature(.solanaMessage(Data()))
            )
            for decision in [DappApprovalDecision.message(.init(approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account), solanaCluster: .devnet)),
                             .addEthereumChain] {
                let result = DappApprovalValidator.resolve(
                    action: .approveMessage(action),
                    decision: decision,
                    context: .init(
                        accounts: [.init(walletId: action.walletId, account: action.account)]
                    )
                )
                switch (decision, result) {
                case (.message, .failure(.invalidDecision)), (.addEthereumChain, .failure(.staleAccount)):
                    break
                default:
                    XCTFail("Invalid decisions must fail validation")
                }
            }
        }
    }

    func testMessageApprovalResolvesEveryPayloadWithOnlyItsRequiredCluster() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let solanaAccount = processorAccount(privateKey: key, coin: .solana)
        let messageData = SolanaMessageFixture.wireMessage(
            accountKeys: [key.publicKeyData(coin: .solana)],
            bodyAfterBlockhash: Data.encodeLength(0)
        )
        let message = WalletCrypto.base58Encode(data: messageData)
        let transaction = try SolanaSigner().preparedTransactionMessageForSigning(
            message: message,
            publicKey: solanaAccount.address
        ).get()
        let legacy = try SolanaSigner().preparedLegacySignAndSendTransaction(
            message: message,
            publicKey: solanaAccount.address
        ).get()
        let serialized = try SolanaSigner().preparedSerializedTransactionForSignAndSend(
            serializedTransaction: WalletCrypto.base58Encode(
                data: Data([1]) + Data(repeating: 0, count: 64) + messageData
            ),
            publicKey: solanaAccount.address
        ).get()
        let options = Solana.PreparedSendOptions(
            clusterHint: .devnet,
            preflightCommitment: .confirmed,
            maxRetries: 3,
            minContextSlot: 12,
            confirmationCommitment: .finalized
        )
        let cases: [(SignMessageAction.Payload, Bool)] = [
            (.signature(.ethereumPersonalMessage(Data("personal message".utf8))), false),
            (.signature(.ethereumTypedData(try XCTUnwrap(PreparedEthereumTypedData(json: WalletCoreProxyTestVectors.typedDataJSON)))), false),
            (.signature(.solanaMessage(Data("solana message".utf8))), false),
            (.signature(.solanaTransaction(transaction)), false),
            (.signature(.solanaTransactions([transaction, transaction])), false),
            (.solanaLegacyBroadcast(legacy, options), true),
            (.solanaSerializedBroadcast(serialized, options), true),
        ]
        for (payload, requiresCluster) in cases {
            let account = processorAccount(privateKey: key, coin: payload.coin)
            let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
            let action = SignMessageAction(
                subject: .signMessage,
                walletId: descriptor.walletID,
                account: account,
                meta: "reviewed",
                payload: payload,
                solanaEndpoints: AuthorityTestSolanaEndpoints().snapshot
            )
            for cluster in [nil] + Solana.Cluster.allCases.map(Optional.some) {
                let result = DappApprovalValidator.resolve(
                    action: .approveMessage(action),
                    decision: .message(.init(approvedAccount: descriptor, solanaCluster: cluster)),
                    context: .init(
                        accounts: [.init(walletId: action.walletId, account: action.account)]
                    )
                )
                guard requiresCluster == (cluster != nil) else {
                    guard case .failure(.invalidDecision) = result else {
                        return XCTFail("The cluster must be present exactly for broadcasts")
                    }
                    continue
                }
                let approval = try result.get()
                guard case .signing(let approvedAccount, let approvedPayload) = approval else {
                    return XCTFail("Expected a resolved signing payload")
                }
                XCTAssertEqual(approvedAccount, descriptor)
                XCTAssertEqual(approvedPayload.coin, payload.coin)
                XCTAssertFalse(approvedPayload.isEthereumTransaction)
                switch (payload, approvedPayload) {
                case (.signature(.ethereumPersonalMessage(let expected)), .signature(.ethereumPersonalMessage(let actual))),
                     (.signature(.solanaMessage(let expected)), .signature(.solanaMessage(let actual))):
                    XCTAssertEqual(actual, expected)
                case (.signature(.ethereumTypedData(let expected)), .signature(.ethereumTypedData(let actual))):
                    XCTAssertEqual(actual, expected)
                case (.signature(.solanaTransaction(let expected)), .signature(.solanaTransaction(let actual))):
                    XCTAssertEqual(actual.messageData, expected.messageData)
                case (.signature(.solanaTransactions(let expected)), .signature(.solanaTransactions(let actual))):
                    XCTAssertEqual(actual.map(\.messageData), expected.map(\.messageData))
                case (.solanaLegacyBroadcast(let expected, _),
                      .solanaLegacyBroadcast(let actual, let actualOptions, let actualCluster, _)):
                    XCTAssertEqual(actual.preparedMessage.messageData, expected.preparedMessage.messageData)
                    XCTAssertEqual(actualCluster, cluster)
                    XCTAssertEqual(actualOptions.rpcOptions as NSDictionary, options.rpcOptions as NSDictionary)
                    XCTAssertEqual(actualOptions.clusterHint, options.clusterHint)
                    XCTAssertEqual(actualOptions.confirmationCommitment, options.confirmationCommitment)
                case (.solanaSerializedBroadcast(let expected, _),
                      .solanaSerializedBroadcast(let actual, let actualOptions, let actualCluster, _)):
                    XCTAssertEqual(actual.preparedMessage.messageData, expected.preparedMessage.messageData)
                    XCTAssertEqual(actualCluster, cluster)
                    XCTAssertEqual(actualOptions.rpcOptions as NSDictionary, options.rpcOptions as NSDictionary)
                    XCTAssertEqual(actualOptions.clusterHint, options.clusterHint)
                    XCTAssertEqual(actualOptions.confirmationCommitment, options.confirmationCommitment)
                default:
                    XCTFail("Approval must preserve the signing mode and payload")
                }
            }
        }
    }

    func testMessageDecisionChecksIdentityBeforeInvalidCluster() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let action = SignMessageAction(
            subject: .signPersonalMessage,
            walletId: "reviewed-wallet",
            account: account,
            meta: "reviewed",
            payload: .signature(.ethereumPersonalMessage(Data()))
        )
        guard case .failure(.staleAccount) = DappApprovalValidator.resolve(
            action: .approveMessage(action),
            decision: .message(.init(
                approvedAccount: WalletAccountDescriptor(walletID: "other-wallet", account: account),
                solanaCluster: .devnet
            )),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)]
            )
        ) else { return XCTFail("A stale account must take precedence over a malformed decision") }
    }

    func testMessageDecisionRejectsAnotherWalletWithTheSameAddress() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            var request = try coin == .ethereum
                ? ethereumRequest(method: "signPersonalMessage", address: account.address,
                                  parameters: ["data": "0x7265766965776564"])
                : solanaRequest(method: "signMessage", publicKey: account.address,
                                parameters: ["message": "7265766965776564", "messageEncoding": "hex"])
            let original = SpecificWalletAccount(walletId: "reviewed-wallet", account: account)
            let duplicate = SpecificWalletAccount(walletId: "duplicate-wallet", account: account)
            request.authorizedAccount = WalletAccountDescriptor(walletID: original.walletId, account: original.account)
            let identity = processorCatalog(accounts: [account]).identity
            let processor = requestProcessorForTesting()
            guard case .approval(let reviewedIntent) = await processor.prepare(
                try requestBindingForTesting(request),
                catalog: WalletReviewCatalog(identity: identity, orderedAccounts: [original, duplicate])
            ),
              case .approveMessage(let reviewed) = reviewedIntent.action else { return XCTFail("Expected a signing review") }
            let approvedAccount = WalletAccountDescriptor(walletID: reviewed.walletId, account: reviewed.account)
            let decision = DappApprovalDecision.message(.init(
                approvedAccount: approvedAccount,
                solanaCluster: nil
            ))
            let approval = try DappApprovalValidator.resolve(
                action: .approveMessage(reviewed),
                decision: decision,
                context: .init(
                    accounts: [.init(walletId: reviewed.walletId, account: reviewed.account)]
                )
            ).get()
            XCTAssertEqual(approval.signingAccount, approvedAccount)

            guard case .approval(let rematerialized) = await processor.prepare(
                try requestBindingForTesting(request),
                catalog: WalletReviewCatalog(identity: identity, orderedAccounts: [duplicate, original])
            ) else { return XCTFail("Reordering must preserve the authorized account") }
            guard case .success(let repeated) = DappApprovalValidator.resolve(
                action: rematerialized.action,
                decision: decision,
                context: .init(
                    accounts: [duplicate, original]
                )
            ) else { return XCTFail("The exact grant must remain valid after reordering") }
            XCTAssertEqual(repeated.signingAccount, approvedAccount)
            guard case .immediate = await processor.prepare(
                try requestBindingForTesting(request),
                catalog: WalletReviewCatalog(identity: identity, orderedAccounts: [duplicate])
            ) else { return XCTFail("A different wallet must not replace the authorized account") }
        }
    }

    func testMessageDecisionChecksAllAccountIdentityFields() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let action = SignMessageAction(
                subject: coin == .ethereum ? .signPersonalMessage : .signMessage,
                walletId: "wallet", account: account, meta: "reviewed",
                payload: coin == .ethereum ? .signature(.ethereumPersonalMessage(Data())) : .signature(.solanaMessage(Data()))
            )
            let exact = WalletAccountDescriptor(walletID: action.walletId, account: account)
            let scopes: [WalletAccountDescriptor] = [
                exact,
                .init(walletID: "other", coin: coin, normalizedAddress: exact.normalizedAddress,
                      derivationPath: exact.derivationPath),
                .init(walletID: exact.walletID, coin: coin == .ethereum ? .solana : .ethereum,
                      normalizedAddress: exact.normalizedAddress, derivationPath: exact.derivationPath),
                .init(walletID: exact.walletID, coin: coin, normalizedAddress: "other-address",
                      derivationPath: exact.derivationPath),
                .init(walletID: exact.walletID, coin: coin, normalizedAddress: exact.normalizedAddress,
                      derivationPath: exact.derivationPath + "/1"),
            ]
            for scope in scopes {
                let result = DappApprovalValidator.resolve(
                    action: .approveMessage(action),
                    decision: .message(.init(approvedAccount: scope, solanaCluster: nil)),
                    context: .init(
                        accounts: [.init(walletId: action.walletId, account: action.account)]
                    )
                )
                if scope == exact {
                    XCTAssertEqual(try result.get().signingAccount, exact)
                } else {
                    guard case .failure(.staleAccount) = result else {
                        return XCTFail("Every signing identity field must match")
                    }
                }
            }
        }
    }

    func testApprovalTransactionDistinguishesChangedNetworkFromUnreadyFee() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let network = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let transaction = TransactionDraft(
            from: account.address, to: account.address, nonce: "0x1", gas: "0x5208",
            value: "0x0", data: "0x", preparedFee: .legacy(gasPrice: 10)
        )
        let action = SendTransactionAction(
            transaction: transaction, resolvedNetwork: network,
            walletId: "wallet", account: account
        )
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            transaction, reviewedNetwork: network,
            approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        ))
        guard case .success(let approval) = DappApprovalValidator.resolve(
            action: .approveTransaction(action),
            decision: .transaction(execution),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)],
                transactionNetwork: action.resolvedNetwork
            )
        ), case .signing(let approvedAccount, .ethereumTransaction(let checked, let approvedNetwork)) = approval else {
            return XCTFail("Expected a ready reconstructed transaction")
        }
        let rebuilt = checked.transaction
        XCTAssertEqual(approvedAccount, execution.review.approvedAccount)
        XCTAssertEqual(approvedNetwork, network)
        XCTAssertEqual(rebuilt.nonce, transaction.nonce)
        XCTAssertEqual(rebuilt.gas, transaction.gas)
        XCTAssertEqual(rebuilt.preparedFee, transaction.preparedFee)

        let replacedAccountAction = SendTransactionAction(
            transaction: transaction, resolvedNetwork: network,
            walletId: "duplicate-wallet", account: account
        )
        guard case .failure(.staleAccount) = DappApprovalValidator.resolve(
            action: .approveTransaction(replacedAccountAction),
            decision: .transaction(execution),
            context: .init(
                accounts: [.init(walletId: replacedAccountAction.walletId, account: replacedAccountAction.account)],
                transactionNetwork: replacedAccountAction.resolvedNetwork
            )
        ) else { return XCTFail("The transaction must remain bound to the reviewed wallet") }

        let changedNetwork = try XCTUnwrap(resolvedEthereumNetworkResolution(source: .alchemy).resolvedNetwork)
        let changedAction = SendTransactionAction(
            transaction: transaction, resolvedNetwork: changedNetwork,
            walletId: "wallet", account: account
        )
        guard case .failure(.staleTransaction) = DappApprovalValidator.resolve(
            action: .approveTransaction(changedAction),
            decision: .transaction(execution),
            context: .init(
                accounts: [.init(walletId: changedAction.walletId, account: changedAction.account)],
                transactionNetwork: changedAction.resolvedNetwork
            )
        ) else { return XCTFail("A changed reviewed network must be stale") }

        let changedDecimals = try XCTUnwrap(resolvedEthereumNetworkResolution(nativeCurrencyDecimals: 6).resolvedNetwork)
        guard case .failure(.staleTransaction) = DappApprovalValidator.resolve(
            action: .approveTransaction(action),
            decision: .transaction(execution),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)],
                transactionNetwork: changedDecimals
            )
        ) else { return XCTFail("Changed native currency decimals must invalidate the reviewed amount") }

        var unready = transaction
        unready.currentBaseFeePerGas = 11
        let unreadyExecution = try XCTUnwrap(preflightedTransactionForTesting(
            unready, reviewedNetwork: network,
            approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
        ))
        guard case .failure(.invalidDecision) = DappApprovalValidator.resolve(
            action: .approveTransaction(action),
            decision: .transaction(unreadyExecution),
            context: .init(
                accounts: [.init(walletId: action.walletId, account: action.account)],
                transactionNetwork: action.resolvedNetwork
            )
        ) else { return XCTFail("Insufficient fees must be an invalid decision") }
    }

    func testPreflightCannotTransferToAnotherPayloadOnTheSameAccountAndNetwork() throws {
        let (_, action, _) = try processorTransactionReview()
        let original = action.transaction
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            original, reviewedNetwork: action.resolvedNetwork,
            approvedAccount: .init(walletID: action.walletId, account: action.account)
        ))
        let changed = TransactionDraft(
            id: original.id, from: original.from, to: original.to, nonce: original.nonce, gas: original.gas,
            value: original.value, data: "0x1234", feeIntent: original.feeIntent, preparedFee: original.preparedFee,
            feeProvenance: original.feeProvenance, currentBaseFeePerGas: original.currentBaseFeePerGas
        )
        let other = SendTransactionAction(transaction: changed, resolvedNetwork: action.resolvedNetwork,
            walletId: action.walletId, account: action.account)
        XCTAssertNotNil(execution.resolved(for: action))
        XCTAssertNil(execution.resolved(for: other))
        guard case .failure(.staleTransaction) = DappApprovalValidator.resolve(
            action: .approveTransaction(other), decision: .transaction(execution),
            context: .init(accounts: [.init(walletId: action.walletId, account: action.account)],
                           transactionNetwork: action.resolvedNetwork)
        ) else { return XCTFail("Changed calldata requires a new review and preflight") }
    }

    func testApprovalTransactionPreservesFullWidthExecutionQuantities() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let network = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let original = TransactionDraft(
            from: account.address, to: account.address, nonce: "0x1",
            value: "0x0", data: "0x", preparedFee: .legacy(gasPrice: 10)
        )
        let action = SendTransactionAction(
            transaction: original, resolvedNetwork: network,
            walletId: "wallet", account: account
        )
        let maximum = TransactionDraft.maximumUInt256
        let fees: [PreparedTransactionFee] = [
            .legacy(gasPrice: maximum),
            .eip1559(maxPriorityFeePerGas: maximum - 1, maxFeePerGas: maximum),
        ]
        for fee in fees {
            var reviewed = original
            reviewed.nonce = "0x00fffffffffffffffe"
            reviewed.gas = "0x00" + maximum.toHexString()
            reviewed.replacePreparedFee(fee, provenance: .init(source: .manual, for: fee))
            reviewed.currentBaseFeePerGas = 1
            reviewed.nextBaseFeePerGas = maximum
            let execution = try XCTUnwrap(preflightedTransactionForTesting(
                reviewed, reviewedNetwork: network,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            ))
            let rebuilt = try XCTUnwrap(execution.resolved(for: action)).transaction
            XCTAssertEqual(rebuilt.nonce, "0xfffffffffffffffe")
            XCTAssertEqual(rebuilt.gas, maximum.toHexString(withPrefix: true))
            XCTAssertEqual(rebuilt.preparedFee, fee)
            XCTAssertEqual(rebuilt.feeProvenance, reviewed.feeProvenance)
            XCTAssertEqual(rebuilt.currentBaseFeePerGas, maximum)
            XCTAssertNil(rebuilt.nextBaseFeePerGas)
        }
    }

    func testApprovalTransactionRejectsInvalidExecutionQuantitiesAtConstruction() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let network = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let transaction = TransactionDraft(
            from: account.address, to: account.address, nonce: "0x1", gas: "0x5208",
            value: "0x0", data: "0x", preparedFee: .legacy(gasPrice: 10)
        )
        let invalidQuantities: [String?] = [
            nil,
            "0x",
            "-1",
            (TransactionDraft.maximumUInt256 + 1).toHexString(withPrefix: true),
        ]
        for nonce in ["0xffffffffffffffff", "0x10000000000000000"] {
            var invalid = transaction
            invalid.nonce = nonce
            XCTAssertFalse(invalid.isReadyForApproval(on: network.network))
            XCTAssertNil(ReviewedTransaction(
                invalid, reviewedNetwork: network, approvedAccount: .init(walletID: "wallet", account: account)
            ))
        }
        for quantity in invalidQuantities {
            for field in [\TransactionDraft.nonce, \TransactionDraft.gas] {
                var invalid = transaction
                invalid[keyPath: field] = quantity
                XCTAssertNil(ReviewedTransaction(
                    invalid, reviewedNetwork: network,
                    approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: account)
                ))
            }
        }
    }

    func testApprovalTransactionRetainsSemanticRejectionsWhenApplying() throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let network = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let original = TransactionDraft(
            from: account.address, to: account.address, nonce: "0x1", gas: "0x5208",
            value: "0x0", data: "0x", preparedFee: .legacy(gasPrice: 10)
        )
        let action = SendTransactionAction(
            transaction: original, resolvedNetwork: network,
            walletId: "wallet", account: account
        )
        let overflow = TransactionDraft.maximumUInt256 + 1
        let invalidEdits: [(String, (inout TransactionDraft) -> Void)] = [
            ("zero gas", { $0.gas = "0x0" }),
            ("legacy fee overflow", {
                $0.replacePreparedFee(.legacy(gasPrice: overflow), provenance: .init(gasPrice: .automatic))
            }),
            ("priority fee overflow", {
                $0.replacePreparedFee(
                    .eip1559(maxPriorityFeePerGas: overflow, maxFeePerGas: overflow),
                    provenance: .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: .automatic)
                )
            }),
            ("maximum fee overflow", {
                $0.replacePreparedFee(
                    .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: overflow),
                    provenance: .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: .automatic)
                )
            }),
            ("priority exceeds maximum", {
                $0.replacePreparedFee(
                    .eip1559(maxPriorityFeePerGas: 11, maxFeePerGas: 10),
                    provenance: .init(maxPriorityFeePerGas: .automatic, maxFeePerGas: .automatic)
                )
            }),
            ("legacy priority provenance", { $0.feeProvenance.maxPriorityFeePerGas = .manual }),
            ("legacy maximum provenance", { $0.feeProvenance.maxFeePerGas = .manual }),
            ("dynamic legacy provenance", {
                $0.replacePreparedFee(
                    .eip1559(maxPriorityFeePerGas: 1, maxFeePerGas: 10),
                    provenance: .init(gasPrice: .manual, maxPriorityFeePerGas: .automatic, maxFeePerGas: .automatic)
                )
            }),
            ("current base fee overflow", { $0.currentBaseFeePerGas = overflow }),
            ("next base fee overflow", { $0.nextBaseFeePerGas = overflow }),
        ]
        for (name, edit) in invalidEdits {
            var invalid = original
            edit(&invalid)
            let execution = try XCTUnwrap(preflightedTransactionForTesting(
                invalid, reviewedNetwork: network,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            ), name)
            XCTAssertNil(execution.resolved(for: action), name)
            guard case .failure(.staleTransaction) = DappApprovalValidator.resolve(
                action: .approveTransaction(action),
                decision: .transaction(execution),
                context: .init(
                    accounts: [.init(walletId: action.walletId, account: action.account)],
                    transactionNetwork: action.resolvedNetwork
                )
            ) else { return XCTFail("Invalid execution fields must remain stale: \(name)") }
        }
    }

    func testEmptyAccountSelectionDisconnectsAfterItsNetworkDisappears() async throws {
        let request = try XCTUnwrap(SafariRequest(json: [
            "id": 1,
            "name": "switchAccount",
            "provider": "unknown",
            "host": "example.com",
            "configurationKey": "https://example.com",
            "enqueueAttempt": "00000000000000000000000000000001",
            "admissionDeadline": dappRequestAdmissionDeadline,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": [String: Any](),
        ]))
        let action = SelectAccountAction(
            coinType: nil,
            selectedAccounts: [],
            initiallyConnectedProviders: [.ethereum],
            network: nil
        )
        let (permit, result) = try await executeProcessor(
            request: request,
            approval: try DappApprovalValidator.resolve(
                action: .switchAccount(action),
                decision: .accountSelection(.init(
                    accounts: [], ethereumNetwork: AuthorityTestNetworks.ethereum
                )),
                context: .init(
                    accounts: []
                )
            ).get(),
            signer: nil
        )
        guard case .completed(let completion) = result else {
            return XCTFail("Disconnecting must not broadcast")
        }
        let response = try XCTUnwrap(completion.response(for: permit))
        XCTAssertNil(response.json(messages: .testingEnglish)["error"])
        XCTAssertEqual(response.mutation, .accounts([.disconnectEthereum]))
    }

    private func executeProcessor(
        request: SafariRequest,
        approval: ResolvedDappApproval.Kind,
        signer: (any WalletSigning)?
    ) async throws -> (ExtensionBridge.ApprovedExecutionPermit, ApprovedExecutionResult) {
        let permit = try processorPermit(request: request, approval: approval)
        (signer as? ProcessorWalletSigner)?.permit = permit
        return (permit, await requestProcessorForTesting().execute(permit: permit, signer: signer))
    }

    private func processorPermit(
        request: SafariRequest,
        approval: ResolvedDappApproval.Kind
    ) throws -> ExtensionBridge.ApprovedExecutionPermit {
        let fixture = try ApprovedExecutionTestFixture()
        if let account = request.authorizedAccount, account.isValid {
            try fixture.establishGrant(account)
        }
        let action: DappRequestAction
        let decision: DappApprovalDecision
        var accounts: [SpecificWalletAccount]?
        switch approval {
        case .accountSelection(let selectionAction, let selection):
            action = request.provider == .unknown ? .switchAccount(selectionAction) : .selectAccount(selectionAction)
            decision = .accountSelection(.init(
                accounts: selection.accounts.map { WalletAccountDescriptor(walletID: $0.walletId, account: $0.account) },
                ethereumNetwork: selection.network
            ))
            accounts = selection.accounts
            for provider in selectionAction.initiallyConnectedProviders {
                guard let coin = WalletCoin.correspondingToInpageProvider(provider) else { continue }
                let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
                try fixture.establishGrant(WalletAccountDescriptor(
                    walletID: "wallet", account: processorAccount(privateKey: key, coin: coin)
                ))
            }
        case .signing(let account, let payload):
            let catalog = WalletReviewCatalog(
                identity: .init(generation: nil, catalogData: Data()),
                orderedAccounts: [account.specificAccount]
            )
            guard case .approval(let prepared) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: try requestBindingForTesting(request), catalog: catalog) else {
                throw CocoaError(.coderInvalidValue)
            }
            action = prepared.action
            switch payload {
            case .ethereumTransaction(let checked, _):
                decision = .transaction(checked)
            case .solanaLegacyBroadcast(_, _, let cluster, _), .solanaSerializedBroadcast(_, _, let cluster, _):
                decision = .message(.init(approvedAccount: account, solanaCluster: cluster))
            default:
                decision = .message(.init(approvedAccount: account, solanaCluster: nil))
            }
        case .addEthereumChain(let addition):
            action = .addEthereumChain(addition)
            decision = .addEthereumChain
        }
        let body: [String: Any]
        switch request.body {
        case .ethereum(let ethereum):
            body = ["address": ethereum.address,
                    "chainId": String.hex(ethereum.currentChainId ?? 1, withPrefix: true),
                    "object": ethereum.parameters ?? [:]]
        case .solana(let solana):
            var parameters = [String: Any]()
            parameters["message"] = solana.message
            parameters["messages"] = solana.messages
            parameters["transaction"] = solana.transaction
            parameters["options"] = solana.sendOptions
            if solana.method == .connect { parameters["onlyIfTrusted"] = solana.onlyIfTrusted }
            if solana.method == .signMessage {
                parameters["messageEncoding"] = solana.signMessageEncoding == .utf8 ? "utf8" : "hex"
                parameters["display"] = solana.displayHex ? "hex" : "utf8"
            }
            body = ["publicKey": solana.publicKey, "object": ["params": parameters]]
        case .unknown:
            body = [:]
        }
        let snapshot = try fixture.enqueue(id: request.id, name: request.name, provider: request.provider, body: body)
        return try fixture.authorize(snapshot: snapshot, action: action, decision: decision, accounts: accounts)
    }

    private func processorAccount(privateKey: WalletPrivateKey, coin: WalletCoin) -> WalletAccount {
        WalletAccount(
            address: WalletCrypto.addressFromPublicKeyData(privateKey.publicKeyData(coin: coin), coin: coin),
            coin: coin,
            derivation: .custom,
            derivationPath: coin == .ethereum ? "m/44'/60'/0'/0/0" : "m/44'/501'/0'/0'",
            publicKey: "",
            extendedPublicKey: ""
        )
    }

    func testNativeIngressRequiresTheExplicitTransportContext() {
        for message: [String: Any] in [
            ["subject": "rpc"],
            [WireProtocol.nativeContextKey: ["source": "worker"]],
            [WireProtocol.nativeContextKey: ["source": "worker", "privateBrowsing": "false"]],
        ] {
            XCTAssertNil(NativeRequestContext.extract(from: message, profileIdentifier: nil))
        }
        for privateBrowsing in [true, false] {
            let message: [String: Any] = [
                WireProtocol.nativeContextKey: ["source": "worker", "privateBrowsing": privateBrowsing],
            ]
            let ingress = NativeRequestContext.extract(from: message, profileIdentifier: nil)
            XCTAssertEqual(ingress?.context.privateBrowsing, privateBrowsing)
            XCTAssertNil(ingress?.message[WireProtocol.nativeContextKey])
        }
    }

    func testPrivateBrowsingUnsupportedErrorIsSpecificAndCorrelated() throws {
        let request = try ethereumRequest(method: "requestAccounts")
        let response = ResponseToExtension(
            for: request,
            payload: .error(.privateBrowsingUnsupported)
        )

        XCTAssertEqual(response.json(messages: .testingEnglish)["id"] as? Int, request.id)
        XCTAssertEqual(
            (response.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String,
            AuthorityMessages.testingEnglish[.privateBrowsingUnsupported]
        )
        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4200)
        XCTAssertEqual(
            response.json(messages: .testingEnglish)["provider"] as? String,
            InpageProvider.ethereum.rawValue
        )
    }

    func testEthereumTransactionHashUsesSignedWireBytes() {
        let signedTransaction =
            "f86c098504a817c800825208943535353535353535353535353535353535353535" +
            "880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d" +
            "3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9" +
            "f3dc64214b297fb1966a3b6d83"
        let expected =
            "0x33469b22e9f636356c4160a87eb19df52b7412e8eac32a4a55ffe88ea8350788"

        XCTAssertEqual(
            EthereumSigner.transactionHash(signedTransaction: signedTransaction),
            expected
        )
        XCTAssertEqual(
            EthereumSigner.transactionHash(
                signedTransaction: "0x" + signedTransaction
            ),
            expected
        )
        XCTAssertNil(EthereumSigner.transactionHash(signedTransaction: ""))
        XCTAssertNil(EthereumSigner.transactionHash(signedTransaction: "0x0"))
        XCTAssertNil(EthereumSigner.transactionHash(signedTransaction: "0xzz"))
    }

    func testUnknownSubmissionResponsesExposeIdentifiersWithoutSuccess() throws {
        XCTAssertEqual(
            ProviderResponseError.transactionSubmissionUnknownCode,
            ProviderResponseError.internalErrorCode
        )
        let transactionHash =
            "0x33469b22e9f636356c4160a87eb19df52b7412e8eac32a4a55ffe88ea8350788"
        let ethereumResponse = EthereumDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: try ethereumRequest(method: "signTransaction"),
                transactionHash: transactionHash
            )
        XCTAssertEqual(
            (ethereumResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String,
            AuthorityMessages.testingEnglish[.transactionSubmissionStatusUnknown]
        )
        XCTAssertEqual(
            (ethereumResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
        let decodedData = try XCTUnwrap(
            (ethereumResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: String]
        )
        XCTAssertEqual(decodedData, ["transactionHash": transactionHash])
        XCTAssertNil(ethereumResponse.json(messages: .testingEnglish)["result"])

        let signature = "transaction-signature"
        let solanaResponse = SolanaDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: try solanaRequest(
                    method: "signAndSendTransaction",
                    publicKey: "public-key"
                ),
                signature: signature
            )
        XCTAssertEqual(
            (solanaResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String,
            AuthorityMessages.testingEnglish[.transactionSubmissionStatusUnknown]
        )
        XCTAssertEqual(
            (solanaResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
        XCTAssertEqual(((solanaResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"] as? String, signature)
        XCTAssertNil(solanaResponse.json(messages: .testingEnglish)["result"])
    }

    func testEthereumBroadcastKeepsCheckpointForAmbiguousOutcomes() throws {
        let request = try ethereumRequest(method: "signTransaction")
        let expectedHash = "0xabc123"
        let recovery = EthereumDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: request,
                transactionHash: expectedHash
            )
        let ambiguousResults: [BroadcastResult] = [
            .accepted("0xdifferent"),
            .submissionUnknown(.ethereum(.transport)),
            .submissionUnknown(.ethereum(.rpc(.unknown))),
            .rejected(.solana(.rpcError(message: "rejected", code: -32_003))),
            .rejected(.ethereum(.transport)),
            .rejected(.ethereum(.rpc(.notSubmitted))),
            .notSubmitted(.ethereum(.rpc(.unknown))),
            .notSubmitted(.solana(.notSubmitted)),
            .confirmationFailed(transactionID: expectedHash, failure: .ethereum(.rpc(.unknown))),
        ]
        for result in ambiguousResults {
            let response = EthereumDappRequestProcessor.transactionBroadcastResponse(
                to: request,
                expectedHash: expectedHash,
                recoveryResponse: recovery,
                result: result
            )
            XCTAssertEqual(
                try encodedResponse(response),
                try encodedResponse(recovery)
            )
        }

        let success = EthereumDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedHash: expectedHash,
            recoveryResponse: recovery,
            result: .accepted("0XABC123")
        )
        XCTAssertEqual(success.json(messages: .testingEnglish)["result"] as? String, expectedHash)
        XCTAssertNil(success.json(messages: .testingEnglish)["error"])

        let serverFailure = EthereumDappRequestProcessor
            .transactionBroadcastResponse(
                to: request,
                expectedHash: expectedHash,
                recoveryResponse: recovery,
                result: .rejected(.ethereum(.rpc(.serverError(
                    -32_000,
                    "transaction rejected",
                    dataJSON: #"{"reason":"nonce"}"#
                ))))
            )
        XCTAssertEqual((serverFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, "transaction rejected")
        XCTAssertEqual((serverFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32_000)
        XCTAssertEqual(
            (serverFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: String],
            ["reason": "nonce"]
        )

        let notSubmitted = EthereumDappRequestProcessor
            .transactionBroadcastResponse(
                to: request,
                expectedHash: expectedHash,
                recoveryResponse: recovery,
                result: .notSubmitted(.ethereum(.rpc(.notSubmitted)))
            )
        XCTAssertEqual((notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
        XCTAssertEqual(
            (notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.internalErrorCode
        )
        XCTAssertNil((notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"])
        XCTAssertNil(notSubmitted.json(messages: .testingEnglish)["result"])
    }

    func testEthereumBroadcastKeepsCheckpointForAlreadyKnownRPCError() throws {
        let request = try ethereumRequest(method: "signTransaction")
        let expectedHash = "0xabc123"
        let recovery = EthereumDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: request,
                transactionHash: expectedHash
            )

        let response = EthereumDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedHash: expectedHash,
            recoveryResponse: recovery,
            result: .submissionUnknown(.ethereum(.rpc(.serverError(
                -32_000,
                "already known",
                dataJSON: nil
            ))))
        )

        let error = try XCTUnwrap(response.json(messages: .testingEnglish)["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual(error["message"] as? String,
            AuthorityMessages.testingEnglish[.transactionSubmissionStatusUnknown] + "\n\nalready known")
        XCTAssertEqual((error["data"] as? [String: Any])?["transactionHash"] as? String, expectedHash)
    }

    func testEthereumUnknownBroadcastPreservesRPCDiagnostics() throws {
        let request = try ethereumRequest(method: "signTransaction")
        let hash = "0xabc123"
        let recovery = EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: request, transactionHash: hash)
        let messages = AuthorityMessages(values: Dictionary(uniqueKeysWithValues:
            AuthorityMessages.Key.allCases.map { ($0, "localized.\($0.rawValue)") }))
        let diagnostics = [
            "intrinsic gas too low: gas 1, minimum needed 21000",
            "insufficient funds for gas * price + value: balance 0, tx cost 21000, overshot 21000",
        ]
        let payloads: [String?] = [nil, "null", "42", #"["detail",7]"#, #"{"transactionHash":"upstream","reason":"validation"}"#]
        for message in diagnostics {
            for rawData in payloads {
                let response = EthereumDappRequestProcessor.transactionBroadcastResponse(
                    to: request, expectedHash: hash, recoveryResponse: recovery,
                    result: .submissionUnknown(.ethereum(.rpc(.serverError(-32_000, message, dataJSON: rawData))))
                )
                let json = response.json(messages: messages)
                let error = try XCTUnwrap(json["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
                XCTAssertEqual(error["message"] as? String, messages[.transactionSubmissionStatusUnknown] + "\n\n" + message)
                let data = try XCTUnwrap(error["data"] as? [String: Any])
                XCTAssertEqual(data["transactionHash"] as? String, hash)
                let rpcError = try XCTUnwrap(data["rpcError"] as? [String: Any])
                XCTAssertEqual(rpcError["code"] as? Int, -32_000)
                XCTAssertEqual(rpcError["message"] as? String, message)
                let expectedData = try rawData.map { try JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) }
                XCTAssertEqual(rpcError["data"] as? NSObject, expectedData as? NSObject)
                let decoded = try XCTUnwrap(ResponseToExtension(json: json))
                XCTAssertEqual(decoded.json(messages: .testingEnglish) as NSDictionary, json as NSDictionary)
            }
        }
    }

    func testSolanaBroadcastKeepsCheckpointForAmbiguousOutcomes() throws {
        let request = try solanaRequest(
            method: "signAndSendTransaction",
            publicKey: "public-key"
        )
        let expectedSignature = "expected-signature"
        let recovery = SolanaDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: request,
                signature: expectedSignature
            )
        let ambiguousResults: [BroadcastResult] = [
            .accepted("different-signature"),
            .submissionUnknown(.solana(.unknown)),
            .submissionUnknown(.solana(.rpcError(message: "upstream timed out", code: -32_603))),
            .rejected(.ethereum(.rpc(.serverError(-32_000, "rejected")))),
            .rejected(.solana(.unknown)),
            .rejected(.solana(.notSubmitted)),
            .rejected(.solana(.confirmationTimedOut(signature: expectedSignature))),
            .notSubmitted(.solana(.unknown)),
            .notSubmitted(.ethereum(.rpc(.notSubmitted))),
            .confirmationFailed(transactionID: "different-signature", failure: .solana(.confirmationTimedOut(signature: expectedSignature))),
            .confirmationFailed(transactionID: expectedSignature, failure: .solana(.confirmationTimedOut(signature: "different-signature"))),
            .confirmationFailed(transactionID: expectedSignature, failure: .solana(.rpcError(message: "rejected", code: -32_003))),
            .confirmationFailed(transactionID: expectedSignature, failure: .ethereum(.transport)),
        ]
        for result in ambiguousResults {
            let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
                to: request,
                expectedSignature: expectedSignature,
                recoveryResponse: recovery,
                result: result
            )
            XCTAssertEqual(
                try encodedResponse(response),
                try encodedResponse(recovery)
            )
        }

        let success = SolanaDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedSignature: expectedSignature,
            recoveryResponse: recovery,
            result: .accepted(expectedSignature)
        )
        XCTAssertEqual(success.json(messages: .testingEnglish)["result"] as? String, expectedSignature)
        XCTAssertNil(success.json(messages: .testingEnglish)["error"])

        let confirmationFailure = SolanaDappRequestProcessor
            .transactionBroadcastResponse(
                to: request,
                expectedSignature: expectedSignature,
                recoveryResponse: recovery,
                result: .confirmationFailed(transactionID: expectedSignature, failure: .solana(.confirmationTimedOut(
                    signature: expectedSignature
                )))
            )
        XCTAssertEqual(
            (confirmationFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String,
            AuthorityMessages.testingEnglish[.solanaConfirmationTimedOut]
        )
        XCTAssertEqual(
            ((confirmationFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"] as? String,
            expectedSignature
        )

        let confirmationRejection = SolanaDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedSignature: expectedSignature,
            recoveryResponse: recovery,
            result: .confirmationFailed(transactionID: expectedSignature,
                failure: .solana(.confirmationFailed(signature: expectedSignature, message: "confirmation rejected", code: -32_004)))
        )
        let confirmationError = try XCTUnwrap(confirmationRejection.json(messages: .testingEnglish)["error"] as? [String: Any])
        XCTAssertEqual(confirmationError["message"] as? String, "confirmation rejected")
        XCTAssertEqual(confirmationError["code"] as? Int, -32_004)
        XCTAssertEqual((confirmationError["data"] as? [String: Any])?["signature"] as? String, expectedSignature)

        let explicitFailure = SolanaDappRequestProcessor
            .transactionBroadcastResponse(
                to: request,
                expectedSignature: expectedSignature,
                recoveryResponse: recovery,
                result: .rejected(.solana(.rpcError(
                    message: "transaction rejected",
                    code: -32_003
                )))
            )
        XCTAssertEqual((explicitFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, "transaction rejected")
        XCTAssertEqual((explicitFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32_003)
        XCTAssertNil(((explicitFailure.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"])

        let notSubmitted = SolanaDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedSignature: expectedSignature,
            recoveryResponse: recovery,
            result: .notSubmitted(.solana(.notSubmitted))
        )
        XCTAssertEqual((notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
        XCTAssertEqual(
            (notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.internalErrorCode
        )
        XCTAssertNil(((notSubmitted.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"])
        XCTAssertNil(notSubmitted.json(messages: .testingEnglish)["result"])
    }

    func testSolanaBroadcastPreservesAuthorizationRejectionWithoutAnUncertainSignature() throws {
        let request = try solanaRequest(method: "signAndSendTransaction", publicKey: "public-key")
        let signature = "expected-signature"
        let recovery = SolanaDappRequestProcessor.transactionSubmissionUnknownResponse(to: request, signature: signature)
        for code in [401, -32_600] {
            let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
                to: request,
                expectedSignature: signature,
                recoveryResponse: recovery,
                result: .rejected(.solana(.authorizationRejected(message: "unauthorized", code: code)))
            ).json(messages: .testingEnglish)
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, code)
            XCTAssertEqual(error["message"] as? String, "unauthorized")
            XCTAssertNil(error["data"])
            XCTAssertNil(response["result"])
        }
    }

    func testSolanaBroadcastKeepsCheckpointForAlreadyProcessedRPCError() throws {
        let request = try solanaRequest(
            method: "signAndSendTransaction",
            publicKey: "public-key"
        )
        let expectedSignature = "expected-signature"
        let recovery = SolanaDappRequestProcessor
            .transactionSubmissionUnknownResponse(
                to: request,
                signature: expectedSignature
            )
        let alreadyProcessed =
            "Transaction simulation failed: " +
            "This transaction has already been processed"

        let failure = BroadcastFailure.solana(.alreadyProcessed(message: alreadyProcessed, code: -32_002))
        for result in [BroadcastResult.submissionUnknown(failure), .rejected(failure)] {
            let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
                to: request, expectedSignature: expectedSignature, recoveryResponse: recovery, result: result
            )
            XCTAssertEqual(try encodedResponse(response), try encodedResponse(recovery))
        }
    }

    func testSolanaBroadcastPreservesBlockhashNotFoundError() throws {
        let request = try solanaRequest(
            method: "signAndSendTransaction",
            publicKey: "public-key"
        )
        let signature = "expected-signature"
        let response = SolanaDappRequestProcessor.transactionBroadcastResponse(
            to: request,
            expectedSignature: signature,
            recoveryResponse: SolanaDappRequestProcessor.transactionSubmissionUnknownResponse(
                to: request, signature: signature
            ),
            result: .rejected(.solana(.blockhashNotFound))
        )
        let error = try XCTUnwrap(response.json(messages: .testingEnglish)["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32003)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.solanaBlockhashNotFound])
        XCTAssertNil(error["data"])
        XCTAssertNil(response.json(messages: .testingEnglish)["result"])
    }

    func testEthereumSendProviderErrorPreservesRPCCodeMessageAndData() {
        let dataJSON =
            #"{"baseFeePerGas":"0x132","minimumPriorityFeePerGas":"0x1"}"#
        let rpcError = EthereumDappRequestProcessor.providerError(
            for: .rpc(
                .serverError(
                    -32_000,
                    "FeeTooLow: EffectivePriorityFeePerGas too low 0 < 1",
                    dataJSON: dataJSON
                )
            )
        )

        XCTAssertEqual(rpcError.code, -32_000)
        XCTAssertEqual(rpcError.context, .dataJSON(dataJSON))
        XCTAssertEqual(
            rpcError.message.rendered(using: .testingEnglish),
            "FeeTooLow: EffectivePriorityFeePerGas too low 0 < 1"
        )

        XCTAssertEqual(
            EthereumDappRequestProcessor.providerError(for: .transport).code,
            -32_603
        )
    }

    func testEthereumSendConnectivityFailureUsesGenericMessage() {
        let transport = EthereumDappRequestProcessor.providerError(for: .transport)
        let unknown = EthereumDappRequestProcessor.providerError(for: .rpc(.unknown))
        let serverFailure = EthereumDappRequestProcessor.providerError(
            for: .rpc(.serverError(-32_000, "server failure", dataJSON: nil))
        )

        XCTAssertEqual(transport.message.rendered(using: .testingEnglish), AuthorityMessages.testingEnglish[.failedToSend])
        XCTAssertEqual(unknown.message.rendered(using: .testingEnglish), AuthorityMessages.testingEnglish[.failedToSend])
        XCTAssertEqual(serverFailure.message.rendered(using: .testingEnglish), "server failure")
        XCTAssertEqual(serverFailure.code, -32_000)
    }

    private func encodedResponse(_ response: ResponseToExtension) throws -> Data {
        return try JSONSerialization.data(
            withJSONObject: response.json(messages: .testingEnglish),
            options: [.sortedKeys]
        )
    }

    private func ethereumRequest(
        method: String,
        address: String = "0x0000000000000000000000000000000000000001",
        requestedChainId: String = "0x1",
        parameters: [String: Any]? = nil
    ) throws -> SafariRequest {
        let requestData = try JSONSerialization.data(withJSONObject: [
            "id": 1,
            "name": method,
            "provider": "ethereum",
            "host": "example.com",
            "configurationKey": "example.com",
            "enqueueAttempt": "00000000000000000000000000000001",
            "admissionDeadline": dappRequestAdmissionDeadline,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": [
                "address": address,
                "chainId": "0x1",
                "object": parameters ?? ["chainId": requestedChainId],
            ],
        ])
        var request = try XCTUnwrap(SafariRequest(data: requestData))
        request.authorizedAccount = method == "requestAccounts" || address.isEmpty ? nil : WalletAccountDescriptor(
            walletID: "wallet", coin: .ethereum,
            normalizedAddress: WalletCoin.ethereum.normalizedAddress(address),
            derivationPath: "m/44'/60'/0'/0/0"
        )
        return request
    }

    private func addEthereumChainRequest(
        chainId: String
    ) throws -> (request: SafariRequest, object: [String: Any]) {
        let object: [String: Any] = [
            "id": 3,
            "name": "addEthereumChain",
            "provider": "ethereum",
            "host": "example.com",
            "configurationKey": "example.com",
            "enqueueAttempt": "00000000000000000000000000000003",
            "admissionDeadline": dappRequestAdmissionDeadline,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "revisions": ["ethereum": 0, "solana": 0],
            "body": [
                "address": "0x0000000000000000000000000000000000000003",
                "chainId": "0x1",
                "object": [
                    "chainId": chainId,
                    "rpcUrls": ["https://rpc.example"],
                    "blockExplorerUrls": [],
                    "nativeCurrency": [
                        "decimals": 18,
                        "name": "Test Ether",
                        "symbol": "TETH",
                    ],
                    "chainName": "Test Network",
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return (try XCTUnwrap(SafariRequest(data: data)), object)
    }

    private func solanaRequest(
        method: String,
        publicKey: String,
        parameters: [String: Any] = [:]
    ) throws -> SafariRequest {
        let requestData = try JSONSerialization.data(withJSONObject: [
            "id": 2,
            "name": method,
            "provider": "solana",
            "host": "example.com",
            "configurationKey": "example.com",
            "enqueueAttempt": "00000000000000000000000000000002",
            "admissionDeadline": dappRequestAdmissionDeadline,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": [
                "publicKey": publicKey,
                "object": ["params": parameters],
            ],
        ])
        var request = try XCTUnwrap(SafariRequest(data: requestData))
        request.authorizedAccount = method == "connect" ? nil : WalletAccountDescriptor(
            walletID: "wallet", coin: .solana, normalizedAddress: publicKey,
            derivationPath: "m/44'/501'/0'/0'"
        )
        return request
    }

    func testAccountAndChainMutationsAreExplicit() throws {
        let address = "0x0000000000000000000000000000000000000001"
        let accounts = ResponseToExtension(
            for: try ethereumRequest(method: "requestAccounts"),
            payload: .result(.strings([address])),
            mutation: .accounts([.ethereum(address: address, chainId: "0x1")])
        )
        XCTAssertEqual(accounts.mutation, .accounts([.ethereum(address: address, chainId: "0x1")]))
        for method in ["addEthereumChain", "switchEthereumChain"] {
            let response = ResponseToExtension(
                for: try ethereumRequest(method: method), payload: .result(.null),
                mutation: .ethereumChain("0x1")
            )
            XCTAssertEqual(response.mutation, .ethereumChain("0x1"))
            XCTAssertEqual(response.addsEthereumChain, method == "addEthereumChain")
            XCTAssertTrue(response.json(messages: .testingEnglish)["result"] is NSNull)
        }
    }

    func testSwitchAccountTreatsAccountlessEthereumAsDisconnectedButKeepsNetwork() async throws {
        let binding = try await switchAccountBinding(chainID: "0xa")
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let catalog = processorCatalog(accounts: [processorAccount(privateKey: key, coin: .ethereum)])
        guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
              case .switchAccount(let action) = actionIntent.action else {
            return XCTFail("Expected switch-account action")
        }

        XCTAssertFalse(action.initiallyConnectedProviders.contains(.ethereum))
        XCTAssertEqual(action.network?.chainId, 10)
        XCTAssertEqual(binding.request.accountSelectionContext?.ethereumChainId, "0xa")
    }

    func testSwitchAccountRetriesUnavailableCustomRouteWithoutChangingTheSelectedChain() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let ethereum = processorAccount(privateKey: key, coin: .ethereum)
        let binding = try await switchAccountBinding(accounts: [.init(walletID: "wallet", account: ethereum)], chainID: "0xa")
        let snapshot = CustomNetworkSnapshot(records: [
            RuntimeTestCatalog.customRecord(chainId: 10, name: "Selected", rpcURL: "https://selected.example")
        ])
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.unavailable)
        let networks = NetworkResolver(catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { .empty }, freshCustomSnapshot: { storage.withLock { $0 } })
        let processor = requestProcessorForTesting(ethereumNetworkResolver: networks.approvalResolution)
        let catalog = processorCatalog(accounts: [ethereum])
        guard case .prepared(.unavailable, _) = await processor.prepare(binding, loadingCatalog: { catalog }) else {
            return XCTFail("A temporary read failure must keep the switch pending")
        }
        storage.withLock { $0 = .loaded(snapshot) }
        guard case .prepared(.approval(let intent), _) = await processor.prepare(binding, loadingCatalog: { catalog }),
              case .switchAccount(let action) = intent.action else { return XCTFail("Expected a fresh review") }
        XCTAssertEqual(action.network?.chainId, 10)
        XCTAssertEqual(action.network?.nodeURLString, "https://selected.example")
    }

    func testSolanaOnlySwitchAndDisconnectSkipSavedEthereumNetwork() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .solana)
        let current = WalletAccountDescriptor(walletID: "wallet", account: account)
        let binding = try await switchAccountBinding(accounts: [current], chainID: "0xa")
        XCTAssertEqual(binding.request.accountSelectionContext?.ethereumChainId, "0xa")
        let otherKey = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 2, count: 32)))
        let other = WalletAccountDescriptor(walletID: "other", account: processorAccount(privateKey: otherKey, coin: .solana))
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()),
            orderedAccounts: [current.specificAccount, other.specificAccount])
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in
            XCTFail("A Solana-only picker must not read Ethereum network storage")
            return .unavailable
        })
        for accounts in [[other], []] {
            guard case .prepared(.approval(let intent), _) = await processor.prepare(binding, loadingCatalog: { catalog }),
                  case .switchAccount(let action) = intent.action else { return XCTFail("Expected Solana selection") }
            XCTAssertNil(action.network)
            XCTAssertEqual(action.initiallyConnectedProviders, [.solana])
            let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAccounts(
                selection: .init(accounts: accounts, ethereumNetwork: nil), approvedAt: Date()
            ))
            let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: { catalog }, networkResolver: { _ in
                XCTFail("Solana changes must not require Ethereum routing")
                return .unavailable
            })
            guard case .approved(let approved) = result, case .accountSelection(_, let selection) = approved.kind else {
                return XCTFail("Expected the Solana change to be approved")
            }
            XCTAssertNil(selection.network)
            XCTAssertEqual(selection.accounts, accounts.map(\.specificAccount))
        }
    }

    func testPrepareReturnsUnauthorizedForUnownedKnownChainSwitch() async throws {
        let request = try ethereumRequest(method: "switchEthereumChain", requestedChainId: "0xa")

        guard case let .immediate(responseResolution) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: processorCatalog(accounts: [])) else {
            return XCTFail("Expected immediate response")
        }
        let response = try XCTUnwrap(responseResolution.response(for: request))

        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.providerNotReady])
    }

    func testPrepareWithoutCatalogReturnsDisconnectedKnownChainSwitch() async throws {
        let request = try ethereumRequest(
            method: "switchEthereumChain",
            address: "",
            requestedChainId: "0xa"
        )

        guard case let .immediate(responseResolution) =
            await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
            return XCTFail("Expected wallet-independent response")
        }
        let response = try XCTUnwrap(responseResolution.response(for: request,
            networkResolver: AuthorityTestNetworks.resolver.resolution))

        XCTAssertTrue(response.json(messages: .testingEnglish)["result"] is NSNull)
        XCTAssertEqual(response.mutation, .ethereumChain("0xa"))
        XCTAssertNil(response.json(messages: .testingEnglish)["error"])
        let catalog = processorCatalog(accounts: [])
        guard case .immediate(let withWalletsResolution) = await requestProcessorForTesting().prepare(
            try requestBindingForTesting(request), catalog: catalog
        ) else { return XCTFail("Expected the same wallet-independent response") }
        let withWallets = try XCTUnwrap(withWalletsResolution.response(for: request,
            networkResolver: AuthorityTestNetworks.resolver.resolution))
        XCTAssertEqual(try encodedResponse(withWallets), try encodedResponse(response))
    }

    func testConnectedChainSwitchUsesBoundAccountWhenAddressIsEmpty() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
        var request = try ethereumRequest(method: "switchEthereumChain", address: "", requestedChainId: "0xa")
        request.authorizedAccount = descriptor
        let binding = try requestBindingForTesting(request)
        let processor = requestProcessorForTesting()
        XCTAssertEqual(binding.request.authorizedAccount, descriptor)
        guard case .needsCatalog = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("An empty address must not hide the bound account's catalog requirement")
        }
        guard case .immediate(.failure(let error)) = await processor.prepare(binding, catalog: processorCatalog(accounts: [])) else {
            return XCTFail("The bound account must still be available")
        }
        XCTAssertEqual(error.code, 4100)
        guard case .immediate(let available) = await processor.prepare(binding, catalog: processorCatalog(accounts: [account])) else {
            return XCTFail("Expected a switch using the available bound account")
        }
        let response = try XCTUnwrap(available.response(for: binding.request,
            networkResolver: AuthorityTestNetworks.resolver.resolution))
        XCTAssertEqual(response.mutation, .ethereumChain("0xa"))
        XCTAssertTrue(response.json(messages: .testingEnglish)["result"] is NSNull)
        XCTAssertNil(response.json(messages: .testingEnglish)["error"])

        var mismatched = try ethereumRequest(method: "switchEthereumChain",
            address: "0x0000000000000000000000000000000000000002", requestedChainId: "0xa")
        mismatched.authorizedAccount = descriptor
        let mismatchedBinding = try requestBindingForTesting(mismatched)
        guard case .immediate(.failure(let mismatch)) = await processor.prepare(
            mismatchedBinding, catalog: processorCatalog(accounts: [account])
        ) else {
            return XCTFail("A nonempty address must still match the bound account")
        }
        XCTAssertEqual(mismatch.code, 4100)
    }

    func testPrepareReturnsUnrecognizedForUnknownChainSwitch() async throws {
        let request = try ethereumRequest(
            method: "switchEthereumChain",
            requestedChainId: "0x7fffffffffffffff"
        )

        let catalog = processorCatalog(accounts: [])
        for preparation in [
            await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(try requestBindingForTesting(request), catalog: catalog),
            await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(try requestBindingForTesting(request), catalog: nil),
        ] {
            guard case let .immediate(responseResolution) = preparation else {
                return XCTFail("Expected wallet-independent response")
            }
            let response = try XCTUnwrap(responseResolution.response(for: request))
            XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4902)
            XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.unrecognizedChainId])
        }
    }

    func testPrepareSolanaConnectReturnsApproval() async throws {
        let request = try solanaRequest(method: "connect", publicKey: "")

        guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: processorCatalog(accounts: [])),
              case .selectAccount(let action) = actionIntent.action else {
            return XCTFail("Expected Solana account selection")
        }

        XCTAssertEqual(action.coinType, .solana)
    }

    func testPrepareSolanaSigningForUnknownAccountReturnsUnauthorizedResponse() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let publicKey = processorAccount(privateKey: key, coin: .solana).address
        let request = try solanaRequest(
            method: "signMessage",
            publicKey: publicKey,
            parameters: [
                "message": "hello",
                "messageEncoding": "utf8",
            ]
        )

        guard case let .immediate(responseResolution) = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: processorCatalog(accounts: [])) else {
            return XCTFail("Expected unauthorized response")
        }
        let response = try XCTUnwrap(responseResolution.response(for: request))

        XCTAssertEqual(response.json(messages: .testingEnglish)["provider"] as? String, "solana")
        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.providerNotReady])
        XCTAssertEqual(response.mutation, .revokeSolana(publicKey))
        XCTAssertNil(response.json(messages: .testingEnglish)["mutation"])
    }

    func testPrepareEthereumAccountRequestReturnsApproval() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let chainSwitch = try fixture.enqueue(id: 1, name: "switchEthereumChain", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": ["chainId": "0xa"]])
        let completion = await ExtensionBridge(store: fixture.store).completeImmediate(handle: chainSwitch.handle, resolution: .ethereumChain("0xa"))
        XCTAssertEqual(completion, .persisted)
        let connection = try fixture.enqueue(id: 2, name: "requestAccounts", provider: .ethereum,
            body: ["address": "", "chainId": "0x1", "object": [:]])
        let binding = try XCTUnwrap(connection.requestBinding)

        guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(binding, catalog: processorCatalog(accounts: [])),
              case .selectAccount(let action) = actionIntent.action else {
            return XCTFail("Expected Ethereum account selection")
        }

        XCTAssertEqual(action.coinType, .ethereum)
        XCTAssertEqual(action.network?.chainId, 10)

        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        let unavailable = requestProcessorForTesting(ethereumNetworkResolver: { _ in .unavailable })
        guard case .unavailable = await unavailable.prepare(binding, catalog: catalog) else {
            return XCTFail("A temporary network read failure must not preselect a different chain")
        }
        let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
        for resolution in [ApprovalNetworkResolution.missing, .catalogOwnedButUnavailable, .repairRequired] {
            let processor = requestProcessorForTesting(ethereumNetworkResolver: { chainID in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(chainID, 10)
                return resolution
            })
            guard case .approval(let intent) = await processor.prepare(binding, catalog: catalog),
                  case .selectAccount(let picker) = intent.action else { return XCTFail("Expected network picker") }
            XCTAssertNil(picker.network)
            XCTAssertNil(DappApprovalValidator.resolveSelection(
                action: picker, selection: .init(accounts: [descriptor], ethereumNetwork: nil),
                accounts: catalog.orderedAccounts, network: AuthorityTestNetworks.ethereum
            ))
            let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAccounts(
                selection: .init(accounts: [descriptor], ethereumNetwork: AuthorityTestNetworks.ethereum),
                approvedAt: fixture.now
            ))
            let result = await resolveApprovalForTesting(consent, refreshWalletCatalog: { catalog })
            guard case .approved(let approved) = result, case .accountSelection(_, let selection) = approved.kind else {
                return XCTFail("Expected the selected network to be approved")
            }
            XCTAssertEqual(selection.network?.chainId, 1)
        }
    }

    func testEthereumInvalidPreparationMatchesWithoutCatalog() async throws {
        let cases: [(method: String, parameters: [String: Any], errorCode: Int?)] = [
            ("signPersonalMessage", [:], nil),
            ("signTypedMessage", [:], nil),
            ("signTypedMessage", ["raw": "{}"], nil),
            ("signTransaction", ["to": "invalid"], -32_602),
            ("signTransaction", ["to": "0x0000000000000000000000000000000000000001", "type": "0x3"], 4200),
            ("ecRecover", [:], nil),
        ]
        for testCase in cases {
            let request = try ethereumRequest(
                method: testCase.method, parameters: testCase.parameters
            )
            let catalog = processorCatalog(accounts: [])
            guard case .immediate(let responseResolution) = await requestProcessorForTesting().prepare(
                try requestBindingForTesting(request), catalog: catalog
            ), case .immediate(let withoutWalletsResolution) =
                await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
                return XCTFail("Expected wallet-independent failure for \(testCase.method)")
            }
            let response = try XCTUnwrap(responseResolution.response(for: request))
            let withoutWallets = try XCTUnwrap(withoutWalletsResolution.response(for: request))
            XCTAssertEqual(try encodedResponse(response), try encodedResponse(withoutWallets))
            XCTAssertNotNil(response.json(messages: .testingEnglish)["error"])
            XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, testCase.errorCode ?? ProviderResponseError.internalErrorCode)
        }
    }

    func testTypedDataAdmissionRejectsInvalidAndOverBudgetInputBeforeLoadingCatalog() async throws {
        let oversizedArray = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [
            "types": ["EIP712Domain": [], "Payload": [["name": "values", "type": "uint256[]"]]],
            "primaryType": "Payload", "domain": [:],
            "message": ["values": Array(repeating: 0, count: 4_097)],
        ] as [String: Any]), encoding: .utf8))
        let numericOverflow = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [
            "types": ["EIP712Domain": [], "Payload": [["name": "value", "type": "uint256"]]],
            "primaryType": "Payload", "domain": [:],
            "message": ["value": String(repeating: "9", count: 79)],
        ] as [String: Any]), encoding: .utf8))
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
        let catalog = processorCatalog(accounts: [account])

        for raw in ["{}", oversizedArray, numericOverflow] {
            for suppliesCatalog in [false, true] {
                let fixture = try ApprovedExecutionTestFixture()
                try fixture.establishGrant(descriptor)
                let snapshot = try fixture.enqueue(
                    id: 1, name: "signTypedMessage", provider: .ethereum,
                    body: ["address": account.address, "chainId": "0x1", "object": ["raw": raw]]
                )
                var catalogReads = 0
                let admission = DappRequestAdmission(
                    store: ExtensionBridge(store: fixture.store), requestProcessor: requestProcessorForTesting(),
                    reviewCatalog: {
                        catalogReads += 1
                        return suppliesCatalog ? catalog : nil
                    }
                )
                let disposition = await admission.materialize(handle: snapshot.handle)
                XCTAssertEqual(disposition, .responseReady)
                XCTAssertEqual(catalogReads, 0)
                guard case .response(let delivery) = fixture.store.delivery.prepareResponseDelivery(
                    handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
                ) else { return XCTFail("Rejected typed data must finish before an approval is needed") }
                let response = try XCTUnwrap(delivery.json["response"] as? [String: Any])
                XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int,
                               ProviderResponseError.internalErrorCode)
                guard case .found(let completed) = fixture.store.execution.load(handle: snapshot.handle) else {
                    return XCTFail("Expected the completed request")
                }
                XCTAssertEqual(completed.phase, .responded)
                XCTAssertNil(completed.nativeDeliveryReceipt)
            }
        }
    }

    func testTypedDataReviewRetainsItsOriginalJSONAndValidatedDigest() async throws {
        var raw = WalletCoreProxyTestVectors.typedDataJSON
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let request = try ethereumRequest(method: "signTypedMessage", address: account.address, parameters: ["raw": raw])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try requestBindingForTesting(request), catalog: processorCatalog(accounts: [account])
        ), case .approveMessage(let action) = intent.action,
           case .signature(.ethereumTypedData(let prepared)) = action.payload else {
            return XCTFail("Expected a validated typed-data review")
        }
        raw = "{}"
        XCTAssertEqual(action.meta, WalletCoreProxyTestVectors.typedDataJSON)
        XCTAssertEqual(prepared.rawJSON, action.meta)
        XCTAssertEqual(WalletEncoding.hexString(prepared.digest), WalletCoreProxyTestVectors.typedDataDigest)
        XCTAssertNil(PreparedEthereumTypedData(json: raw))
    }

    func testCancelledTypedDataAdmissionLeavesValidRequestQueued() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(descriptor)
        let snapshot = try fixture.enqueue(
            id: 1, name: "signTypedMessage", provider: .ethereum,
            body: ["address": account.address, "chainId": "0x1",
                   "object": ["raw": WalletCoreProxyTestVectors.typedDataJSON]]
        )
        let catalog = processorCatalog(accounts: [account])
        let processor = requestProcessorForTesting()
        let binding = try XCTUnwrap(snapshot.requestBinding)
        var catalogReads = 0
        let admission = DappRequestAdmission(
            store: ExtensionBridge(store: fixture.store), requestProcessor: processor,
            reviewCatalog: { catalogReads += 1; return catalog }
        )
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            guard case .unavailable = await processor.prepare(binding, catalog: catalog) else {
                XCTFail("Cancelled typed-data parsing must not become a malformed-payload failure")
                return DappAdmissionDisposition.responseReady
            }
            return await admission.materialize(handle: snapshot.handle)
        }
        let disposition = await cancelled.value
        XCTAssertEqual(disposition, .unavailable)
        XCTAssertEqual(catalogReads, 0)
        guard case .found(let queued) = fixture.store.execution.load(handle: snapshot.handle) else {
            return XCTFail("Expected the original request to remain available")
        }
        XCTAssertEqual(queued.phase, .queued)
        XCTAssertNil(queued.nativeDeliveryReceipt)
        let retry = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(retry, .approvalRequired)
        XCTAssertEqual(catalogReads, 1)
    }

    func testCustomNetworkRepairStatusStopsAdditionBeforeApprovalAndKeepsSavedRoutes() async throws {
        let suiteName = "org.lil.wallet.tests.network-approval.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let savedNetwork = approvedEthereumNetwork()
        defaults.set(try JSONEncoder().encode([savedNetwork]), forKey: SharedDefaults.customEthereumNetworksKey)
        let cache = CustomNetworkCache(loader: { SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { resolver.approvalResolution(chainId: $0) })
        let request = try addEthereumChainRequest(chainId: "0xfaf2").request
        let binding = try requestBindingForTesting(request)
        let missingSwitch = try ethereumRequest(method: "switchEthereumChain", address: "", parameters: ["chainId": "0xfaf2"])
        let switchBinding = try requestBindingForTesting(missingSwitch)
        guard case .immediate(.failure(let missingError)) = await processor.prepare(switchBinding, catalog: nil) else {
            return XCTFail("A missing network in healthy storage must return an unknown-chain error")
        }
        XCTAssertEqual(missingError.code, 4902)
        guard case .approval(let healthyIntent) = await processor.prepare(binding, catalog: nil),
              case .addEthereumChain = healthyIntent.action else {
            return XCTFail("A missing network in healthy storage must remain addable")
        }
        let consent = try XCTUnwrap(ApprovalReview(intent: healthyIntent).acceptAddEthereumChain(approvedAt: Date()))
        let savedObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(savedNetwork))
        let mixedArchive = try JSONSerialization.data(withJSONObject: [
            savedObject, ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ])
        defaults.set(mixedArchive, forKey: SharedDefaults.customEthereumNetworksKey)

        guard case .immediate(.failure(let error)) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("A new chain must report repair guidance before asking for approval")
        }
        XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
        XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)
        guard case .immediate(.failure(let switchError)) = await processor.prepare(switchBinding, catalog: nil) else {
            return XCTFail("Switching to a missing network must report repair guidance instead of retrying")
        }
        XCTAssertEqual(switchError, error)
        let response = try XCTUnwrap(ImmediateResolution.failure(error).response(for: request))
        let wireError = try XCTUnwrap(response.json(messages: .testingEnglish)["error"] as? [String: Any])
        XCTAssertEqual(wireError["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        XCTAssertNil(response.json(messages: .testingEnglish)["result"])
        XCTAssertEqual(cache.snapshot().orderedEntries.map(\.chainId), [64_240])
        guard case .resolved(let savedRoute) = resolver.approvalResolution(chainId: 64_240) else {
            return XCTFail("A valid saved network must remain usable")
        }
        XCTAssertEqual(savedRoute.rpcURL, savedNetwork.defaultRpcURL)
        let switchRequest = try ethereumRequest(method: "switchEthereumChain", address: "", parameters: ["chainId": "0xfaf0"])
        guard case .immediate(.ethereumChain("0xfaf0")) = await processor.prepare(
            try requestBindingForTesting(switchRequest), catalog: nil
        ) else { return XCTFail("Switching to a salvaged network must remain available") }
        let existingAddition = try ethereumRequest(
            method: "addEthereumChain", address: "", parameters: try XCTUnwrap(savedObject as? [String: Any])
        )
        let matchingProcessor = requestProcessorForTesting(
            ethereumNetworkResolver: { resolver.approvalResolution(chainId: $0) },
            customDefinitionResult: { definition in
                XCTAssertEqual(definition.chainId, savedNetwork.chainId)
                return .matching
            }
        )
        guard case .immediate(.ethereumChain("0xfaf0")) = await matchingProcessor.prepare(
            try requestBindingForTesting(existingAddition), catalog: nil
        ) else { return XCTFail("An already saved matching network must not require repair or another approval") }

        let revalidated = await resolveApprovalForTesting(consent, refreshWalletCatalog: {
            XCTFail("Chain addition must not read or authenticate wallets")
            return nil
        }, networkResolver: { resolver.approvalResolution(chainId: $0) })
        guard case .immediate(.failure(let changedError)) = revalidated else {
            return XCTFail("Corruption after review must stop execution with repair guidance")
        }
        XCTAssertEqual(changedError, error)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), mixedArchive)

        defaults.set(Data("{".utf8), forKey: SharedDefaults.customEthereumNetworksKey)
        guard case .immediate(.failure(let unreadableError)) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("Unreadable archives must also provide repair guidance before approval")
        }
        XCTAssertEqual(unreadableError, error)
        guard case .immediate(.failure(let unreadableSwitchError)) = await processor.prepare(switchBinding, catalog: nil) else {
            return XCTFail("Unreadable archives must also provide repair guidance when switching")
        }
        XCTAssertEqual(unreadableSwitchError, error)
        XCTAssertTrue(cache.snapshot().orderedEntries.isEmpty)
    }

    func testEthereumPreparationPreservesUnavailableNetworkStatus() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let catalog = processorCatalog(accounts: [account])
        let requests = [
            try ethereumRequest(method: "signTransaction", address: account.address,
                                parameters: ["from": account.address, "to": account.address, "value": "0x1"]),
            try ethereumRequest(method: "switchEthereumChain", address: account.address,
                                parameters: ["chainId": "0xa"]),
            try addEthereumChainRequest(chainId: "0x7ffffffffffffffe").request,
        ]
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .unavailable })
        for request in requests {
            let binding = try requestBindingForTesting(request)
            guard case .unavailable = await processor.prepare(binding, catalog: nil),
                  case .unavailable = await processor.prepare(binding, catalog: catalog) else {
                return XCTFail("Unavailable networks must not produce terminal responses")
            }
        }
        let repairRequired = requestProcessorForTesting(ethereumNetworkResolver: { _ in .repairRequired })
        for request in requests {
            guard case .immediate(.failure(let error)) = await repairRequired.prepare(
                try requestBindingForTesting(request), catalog: nil
            ) else { return XCTFail("Damaged network storage must return repair guidance without retrying") }
            XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
            XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)
        }
        let brokenCatalog = requestProcessorForTesting(ethereumNetworkResolver: { _ in .catalogOwnedButUnavailable })
        for request in requests {
            for walletCatalog in [nil, catalog] {
                guard case .immediate(.failure(let error)) = await brokenCatalog.prepare(
                    try requestBindingForTesting(request), catalog: walletCatalog
                ) else { return XCTFail("An unusable bundled route must fail without retrying or requesting approval") }
                XCTAssertEqual(error, .internalError)
            }
        }
        let missing = requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing })
        for (request, code) in zip(requests.prefix(2), [-32603, 4902]) {
            guard case .immediate(let resolution) = await missing.prepare(try requestBindingForTesting(request), catalog: nil) else {
                return XCTFail("Confirmed missing networks must still produce terminal responses")
            }
            let response = try XCTUnwrap(resolution.response(for: request))
            XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, code)
        }
    }

    func testEthereumPreparationDefersOnlyWhenCatalogIsRequired() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        let cases: [(method: String, parameters: [String: Any])] = [
            ("requestAccounts", [:]),
            ("signPersonalMessage", ["data": "0x01"]),
            ("signTypedMessage", ["raw": WalletCoreProxyTestVectors.typedDataJSON]),
            ("signTransaction", ["from": account.address, "to": account.address, "value": "0x1"]),
            ("switchEthereumChain", ["chainId": "0xa"]),
        ]
        for testCase in cases {
            let request = try ethereumRequest(
                method: testCase.method,
                address: account.address,
                parameters: testCase.parameters
            )
            guard case .needsCatalog = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: nil) else {
                return XCTFail("Expected a catalog requirement")
            }
            let catalog = processorCatalog(accounts: [account])
            let prepared = await requestProcessorForTesting().prepare(try requestBindingForTesting(request), catalog: catalog)
            switch prepared {
            case .needsCatalog:
                XCTFail("A supplied catalog must satisfy the preparation requirement")
            case .unavailable:
                XCTFail("Expected available test network")
            case .approval(let intent):
                switch (testCase.method, intent.action) {
                case ("requestAccounts", .selectAccount(let action)):
                    XCTAssertEqual(action.selectedAccounts.map(\.account), [account])
                case ("signPersonalMessage", .approveMessage(let action)),
                     ("signTypedMessage", .approveMessage(let action)):
                    XCTAssertEqual(action.account, account)
                case ("signTransaction", .approveTransaction(let action)):
                    XCTAssertEqual(action.account, account)
                default:
                    XCTFail("Unexpected approval for \(testCase.method)")
                }
            case .immediate(let resolution):
                XCTAssertEqual(testCase.method, "switchEthereumChain")
                let response = try XCTUnwrap(resolution.response(for: request,
                    networkResolver: AuthorityTestNetworks.resolver.resolution))
                XCTAssertTrue(response.json(messages: .testingEnglish)["result"] is NSNull)
                XCTAssertEqual(response.mutation, .ethereumChain("0xa"))
                XCTAssertNil(response.json(messages: .testingEnglish)["error"])
            }
        }
    }

    func testEthereumChainAdditionPreparationDoesNotRequireCatalog() async throws {
        let request = try addEthereumChainRequest(chainId: "0x7ffffffffffffffe").request
        let catalog = processorCatalog(accounts: [])
        guard case .approval(let withWalletsIntent) =
                await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(try requestBindingForTesting(request), catalog: catalog),
              case .addEthereumChain(let withWallets) = withWalletsIntent.action,
              case .approval(let withoutWalletsIntent) =
                await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(try requestBindingForTesting(request), catalog: nil),
              case .addEthereumChain(let withoutWallets) = withoutWalletsIntent.action else {
            return XCTFail("Expected wallet-independent chain approval")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(
            try encoder.encode(withWallets.chainToAdd),
            try encoder.encode(withoutWallets.chainToAdd)
        )
    }

    func testExistingCustomChainAdditionRejectsUnusableRPCURLsWithoutRetrying() async throws {
        let custom = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let bundled = try XCTUnwrap(resolvedEthereumNetworkResolution(source: .alchemy).resolvedNetwork)
        for urls in [[], ["ws://rpc.example"], ["not a URL", "https://"]] {
            var definition = approvedEthereumNetwork()
            definition.rpcUrls = urls
            let parameters = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(definition)) as? [String: Any])
            let request = try ethereumRequest(method: "addEthereumChain", address: "", parameters: parameters)
            let binding = try requestBindingForTesting(request)
            let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(custom) },
                customDefinitionResult: { _ in
                    XCTFail("Invalid URLs must be rejected before reading custom definitions")
                    return .unavailable
                })
            guard case .immediate(.failure(let error)) = await processor.prepare(binding, catalog: nil) else {
                return XCTFail("Unusable RPC URLs must produce a terminal error")
            }
            XCTAssertEqual(error.message, .localized(.somethingWentWrong))
            let bundledProcessor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(bundled) },
                customDefinitionResult: { _ in
                    XCTFail("Bundled chains must not read custom definitions")
                    return .unavailable
                })
            guard case .immediate(.ethereumChain(let chainID)) = await bundledProcessor.prepare(binding, catalog: nil) else {
                return XCTFail("Bundled chain handling must remain unchanged")
            }
            XCTAssertEqual(chainID, definition.chainId)
        }
    }

    func testExistingCustomChainAdditionPreparationRetriesUnavailableDefinitions() async throws {
        let network = approvedEthereumNetwork()
        let parameters = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any])
        let request = try ethereumRequest(method: "addEthereumChain", address: "", parameters: parameters)
        let binding = try requestBindingForTesting(request)
        let resolvedNetwork = try XCTUnwrap(resolvedEthereumNetworkResolution().resolvedNetwork)
        let definitionState = Mutex(CustomNetworkInsertionResult.unavailable)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(resolvedNetwork) },
            customDefinitionResult: { _ in definitionState.withLock { $0 } })
        for transient in [CustomNetworkInsertionResult.unavailable, .busy] {
            definitionState.withLock { $0 = transient }
            guard case .unavailable = await processor.prepare(binding, catalog: nil) else {
                return XCTFail("Temporary definition failures must leave admission retryable")
            }
        }
        definitionState.withLock { $0 = .matching }
        guard case .immediate(.ethereumChain(let chainID)) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("A recovered definition must complete the same request")
        }
        XCTAssertEqual(chainID, network.chainId)
        definitionState.withLock { $0 = .conflict }
        guard case .immediate(.failure(let error)) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("A conflicting definition remains terminal")
        }
        XCTAssertEqual(error.message, .localized(.somethingWentWrong))

        let catalogNetwork = try XCTUnwrap(resolvedEthereumNetworkResolution(source: .alchemy).resolvedNetwork)
        let bundled = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(catalogNetwork) },
            customDefinitionResult: { _ in
                XCTFail("Bundled chains must not read custom definitions")
                return .unavailable
            })
        guard case .immediate(.ethereumChain(let bundledChainID)) = await bundled.prepare(binding, catalog: nil) else {
            return XCTFail("Expected the existing bundled chain")
        }
        XCTAssertEqual(bundledChainID, network.chainId)
    }

    func testResponseToExtensionPreservesEncodedRPCErrorData() throws {
        let requestJSON: [String: Any] = [
            "id": 42,
            "name": "signTransaction",
            "provider": "ethereum",
            "host": "example.com",
            "configurationKey": "example.com",
            "enqueueAttempt": "00000000000000000000000000000001",
            "admissionDeadline": dappRequestAdmissionDeadline,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": [
                "address":
                    "0x0000000000000000000000000000000000000001",
                "chainId": "0x1",
                "object": [
                    "to":
                        "0x0000000000000000000000000000000000000002",
                ],
            ],
        ]
        let requestData = try JSONSerialization.data(
            withJSONObject: requestJSON
        )
        let request = try XCTUnwrap(SafariRequest(data: requestData))
        let response = ResponseToExtension(
            for: request,
            payload: .error(
                ProviderResponseError(
                    message: "transaction underpriced",
                    code: -32_000,
                    context: .dataJSON("null")
                )
            )
        )

        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, "transaction underpriced")
        XCTAssertEqual((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32_000)
        XCTAssertTrue((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] is NSNull)
        XCTAssertEqual(response.json(messages: .testingEnglish)["provider"] as? String, "ethereum")
        XCTAssertNil((response.json(messages: .testingEnglish)["mutation"] as? [String: Any])?["publicKey"])
        XCTAssertNil(((response.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"])
        XCTAssertNil(response.mutation)

        let canceledResponse = ResponseToExtension(
            for: request,
            payload: .error(
                ProviderResponseError(
                    message: AuthorityMessages.testingEnglish[.canceled],
                    code: 4001
                )
            )
        )
        XCTAssertEqual((canceledResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.canceled])
        XCTAssertEqual((canceledResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, 4001)

        let unrecognizedChainResponse = ResponseToExtension(
            for: request,
            payload: .error(
                ProviderResponseError(
                    message: AuthorityMessages.testingEnglish[.unrecognizedChainId],
                    code: 4902
                )
            )
        )
        XCTAssertEqual(
            (unrecognizedChainResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["message"] as? String,
            AuthorityMessages.testingEnglish[.unrecognizedChainId]
        )
        XCTAssertEqual(
            (unrecognizedChainResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int,
            4902
        )

        let codeLessResponse = ResponseToExtension(
            for: request,
            payload: .error(
                ProviderResponseError(message: "generic failure")
            )
        )
        XCTAssertEqual((codeLessResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["code"] as? Int, -32_603)

        let publicKeyResponse = ResponseToExtension(
            for: try solanaRequest(method: "signMessage", publicKey: "public-key", parameters: [:]),
            payload: .error(
                ProviderResponseError(
                    message: AuthorityMessages.testingEnglish[.providerNotReady],
                    code: 4100,
                    context: .unauthorizedPublicKey("public-key")
                )
            ),
            mutation: .revokeSolana("public-key")
        )
        XCTAssertEqual(publicKeyResponse.mutation, .revokeSolana("public-key"))
        XCTAssertNil(publicKeyResponse.json(messages: .testingEnglish)["mutation"])
        XCTAssertNil((publicKeyResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"])
        XCTAssertNil(((publicKeyResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"])

        let signatureResponse = ResponseToExtension(
            for: request,
            payload: .error(
                ProviderResponseError(
                    message: AuthorityMessages.testingEnglish[.failedToSend],
                    code: -32_005,
                    context: .transactionSignature("signature")
                )
            )
        )
        XCTAssertEqual(
            ((signatureResponse.json(messages: .testingEnglish)["error"] as? [String: Any])?["data"] as? [String: Any])?["signature"] as? String,
            "signature"
        )
        XCTAssertNil((signatureResponse.json(messages: .testingEnglish)["mutation"] as? [String: Any])?["publicKey"])
    }

    func testEthereumTransactionFeeModeInferenceAndLegacyNonceOwnership() throws {
        let automatic = ethereumTransfer(parameters: [
            "nonce": "0x2a",
        ])
        XCTAssertEqual(automatic?.feeIntent, .automatic)
        XCTAssertNil(automatic?.preparedFee)
        XCTAssertNil(automatic?.nonce)

        let explicitLegacy = ethereumTransfer(parameters: [
            "type": "0x0",
        ])
        XCTAssertEqual(explicitLegacy?.feeIntent, .legacy(gasPrice: nil))
        XCTAssertNil(explicitLegacy?.preparedFee)

        let inferredLegacy = try XCTUnwrap(ethereumTransfer(parameters: [
            "gasPrice": "0x7",
        ]))
        XCTAssertEqual(inferredLegacy.feeIntent, .legacy(gasPrice: BigUInt(7)))
        XCTAssertEqual(inferredLegacy.preparedFee, .legacy(gasPrice: BigUInt(7)))
        XCTAssertEqual(inferredLegacy.gasPrice, "0x7")
        XCTAssertEqual(inferredLegacy.feeProvenance.gasPrice, .dapp)
        XCTAssertNil(inferredLegacy.feeProvenance.maxPriorityFeePerGas)
        XCTAssertNil(inferredLegacy.feeProvenance.maxFeePerGas)
    }

    func testEthereumTransactionLeavesNonceSelectionToTheWallet() throws {
        let transaction = try XCTUnwrap(ethereumTransfer(parameters: ["nonce": "0x9"]))
        XCTAssertNil(transaction.nonce)
    }

    func testEthereumTransactionParsesCompleteAndPartialEIP1559Fees() throws {
        let complete = try XCTUnwrap(ethereumTransfer(parameters: [
            "type": "0x2",
            "maxPriorityFeePerGas": "0x2",
            "maxFeePerGas": "0x9",
        ]))
        XCTAssertEqual(
            complete.feeIntent,
            .eip1559(
                maxPriorityFeePerGas: BigUInt(2),
                maxFeePerGas: BigUInt(9)
            )
        )
        XCTAssertEqual(
            complete.preparedFee,
            .eip1559(
                maxPriorityFeePerGas: BigUInt(2),
                maxFeePerGas: BigUInt(9)
            )
        )
        XCTAssertEqual(complete.feeProvenance.maxPriorityFeePerGas, .dapp)
        XCTAssertEqual(complete.feeProvenance.maxFeePerGas, .dapp)
        XCTAssertNil(complete.gasPrice)

        let priorityOnly = try XCTUnwrap(ethereumTransfer(parameters: [
            "maxPriorityFeePerGas": "0x3",
        ]))
        XCTAssertEqual(
            priorityOnly.feeIntent,
            .eip1559(
                maxPriorityFeePerGas: BigUInt(3),
                maxFeePerGas: nil
            )
        )
        XCTAssertNil(priorityOnly.preparedFee)
        XCTAssertEqual(priorityOnly.feeProvenance.maxPriorityFeePerGas, .dapp)
        XCTAssertNil(priorityOnly.feeProvenance.maxFeePerGas)

        let maxFeeOnly = try XCTUnwrap(ethereumTransfer(parameters: [
            "type": "0x2",
            "maxFeePerGas": "0xa",
        ]))
        XCTAssertEqual(
            maxFeeOnly.feeIntent,
            .eip1559(
                maxPriorityFeePerGas: nil,
                maxFeePerGas: BigUInt(10)
            )
        )
        XCTAssertNil(maxFeeOnly.preparedFee)
        XCTAssertNil(maxFeeOnly.feeProvenance.maxPriorityFeePerGas)
        XCTAssertEqual(maxFeeOnly.feeProvenance.maxFeePerGas, .dapp)

        let accessListOnly = ethereumTransfer(parameters: [
            "accessList": [],
        ])
        XCTAssertEqual(
            accessListOnly?.feeIntent,
            .eip1559(maxPriorityFeePerGas: nil, maxFeePerGas: nil)
        )
        XCTAssertEqual(accessListOnly?.accessList, [])
    }

    func testEthereumTransactionRejectsFeeModeConflictsAndUnsupportedTypes() {
        let conflicts: [[String: Any]] = [
            ["gasPrice": "0x1", "maxFeePerGas": "0x2"],
            ["gasPrice": "0x1", "maxPriorityFeePerGas": "0x1"],
            ["gasPrice": "0x1", "accessList": []],
            ["type": "0x0", "maxFeePerGas": "0x2"],
            ["type": "0x0", "maxPriorityFeePerGas": "0x1"],
            ["type": "0x0", "accessList": []],
            ["type": "0x2", "gasPrice": "0x1"],
        ]
        for parameters in conflicts {
            XCTAssertNil(
                ethereumTransfer(parameters: parameters),
                "Expected conflicting transaction fields to be rejected: \(parameters)"
            )
        }

        for type in ["0x1", "0x3", "0x4", "0x5", "0xffff"] {
            XCTAssertNil(
                ethereumTransfer(parameters: ["type": type]),
                "Expected unsupported transaction type \(type) to be rejected"
            )
        }
        XCTAssertNil(ethereumTransfer(parameters: ["type": 2]))
    }

    func testEthereumTransactionParsingErrorsDistinguishInvalidParametersFromUnsupportedTypes() {
        let malformedParameters: [[String: Any]] = [
            ["gasPrice": "0x1", "maxFeePerGas": "0x2"],
            [
                "accessList": [[
                    "address": "0x1",
                    "storageKeys": [],
                ]],
            ],
            [
                "maxPriorityFeePerGas": "0x3",
                "maxFeePerGas": "0x2",
            ],
            ["data": 1],
            ["data": "not hex"],
            ["to": "0x1"],
            ["type": 2],
            ["type": "0x" + String(repeating: "f", count: 65)],
        ]

        for parameters in malformedParameters {
            XCTAssertEqual(
                ethereumTransferParsingError(parameters: parameters),
                .invalidParameters,
                "Expected invalid parameters for \(parameters)"
            )
        }
        XCTAssertEqual(
            ethereumTransfer(parameters: ["gasPrice": "0x00"])?.feeIntent,
            .legacy(gasPrice: BigUInt(0))
        )
        XCTAssertEqual(
            ethereumTransfer(parameters: ["type": "0x00"])?.feeIntent,
            .legacy(gasPrice: nil)
        )
        XCTAssertEqual(
            ethereumTransferParsingError(
                parameters: ["chainId": "0x1"],
                selectedChainID: "0x64"
            ),
            .invalidParameters
        )
        XCTAssertEqual(
            ethereumTransactionParsingError(parameters: [:]),
            .invalidParameters
        )
        XCTAssertEqual(
            ethereumTransferParsingError(parameters: [
                "type": "0x1",
                "gasPrice": "0x00",
            ]),
            .unsupportedTransactionType
        )
        XCTAssertEqual(
            ethereumTransferParsingError(parameters: [
                "type": "0x1",
                "accessList": [[
                    "address": "0x1",
                    "storageKeys": [],
                ]],
            ]),
            .invalidParameters
        )
        XCTAssertEqual(
            ethereumTransferParsingError(
                parameters: [
                    "type": "0x1",
                    "chainId": "0x1",
                ],
                selectedChainID: "0x64"
            ),
            .invalidParameters
        )
        XCTAssertEqual(
            ethereumTransferParsingError(parameters: [
                "type": "0x3",
                "gasPrice": "0x1",
                "maxFeePerGas": "0x2",
            ]),
            .invalidParameters
        )
        XCTAssertEqual(
            ethereumTransferParsingError(parameters: [
                "type": "0x3",
                "maxPriorityFeePerGas": "0x3",
                "maxFeePerGas": "0x2",
            ]),
            .invalidParameters
        )

        for type in ["0x1", "0x3", "0x4", "0x5", "0xffff"] {
            XCTAssertEqual(
                ethereumTransferParsingError(parameters: ["type": type]),
                .unsupportedTransactionType,
                "Expected unsupported transaction type for \(type)"
            )
        }
    }

    func testEthereumTransactionParsingErrorsMapToProviderCodes() {
        let invalidParameters = EthereumDappRequestProcessor
            .transactionProviderError(for: .invalidParameters)
        XCTAssertEqual(invalidParameters.message.rendered(using: .testingEnglish), AuthorityMessages.testingEnglish[.somethingWentWrong])
        XCTAssertEqual(invalidParameters.code, -32_602)

        let unsupportedType = EthereumDappRequestProcessor
            .transactionProviderError(for: .unsupportedTransactionType)
        XCTAssertEqual(unsupportedType.message.rendered(using: .testingEnglish), AuthorityMessages.testingEnglish[.somethingWentWrong])
        XCTAssertEqual(unsupportedType.code, 4200)
    }

    func testEthereumTransactionRejectsMalformedOverflowingOrUnsafeFeeQuantities() {
        let malformedValues: [Any] = [
            "0x",
            "1",
            "0xgg",
            NSNull(),
        ]
        for value in malformedValues {
            XCTAssertNil(
                ethereumTransfer(parameters: ["gasPrice": value]),
                "Expected malformed gas price to be rejected: \(value)"
            )
        }

        let overflowingUInt256 = "0x1" + String(repeating: "0", count: 64)
        XCTAssertNil(ethereumTransfer(parameters: [
            "gasPrice": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "maxFeePerGas": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "maxPriorityFeePerGas": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "type": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "chainId": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "gas": overflowingUInt256,
        ]))
        XCTAssertNil(ethereumTransfer(parameters: [
            "value": overflowingUInt256,
        ]))

        XCTAssertEqual(
            ethereumTransfer(parameters: ["gasPrice": "0x0"])?.feeIntent,
            .legacy(gasPrice: BigUInt(0))
        )
        XCTAssertEqual(
            ethereumTransfer(parameters: ["gasPrice": "0x00"])?.feeIntent,
            .legacy(gasPrice: BigUInt(0))
        )
        let uppercasePrefixedLegacy = ethereumTransfer(parameters: [
            "gasPrice": "0X1",
        ])
        XCTAssertEqual(
            uppercasePrefixedLegacy?.feeIntent,
            .legacy(gasPrice: BigUInt(1))
        )
        XCTAssertEqual(uppercasePrefixedLegacy?.gasPrice, "0X1")
        let zeroPriority = ethereumTransfer(parameters: [
            "maxPriorityFeePerGas": "0x0",
        ])
        XCTAssertEqual(
            zeroPriority?.feeIntent,
            .eip1559(
                maxPriorityFeePerGas: BigUInt(),
                maxFeePerGas: nil
            )
        )
        XCTAssertNil(zeroPriority?.preparedFee)
        XCTAssertNil(ethereumTransfer(parameters: [
            "maxPriorityFeePerGas": "0x3",
            "maxFeePerGas": "0x2",
        ]))
    }

    func testEthereumUInt256QuantityParserIsLiberalBoundedAndCaseInsensitive() throws {
        let maximum = "0x" + String(repeating: "F", count: 64)
        let parsedMaximum = try XCTUnwrap(
            EthereumQuantity.parseUInt256(maximum)
        )
        XCTAssertEqual(parsedMaximum.toData(), Data(repeating: 0xff, count: 32))
        XCTAssertEqual(EthereumQuantity.parseUInt256("0x0"), BigUInt(0))
        XCTAssertEqual(EthereumQuantity.parseUInt256("0xaBcDeF"), BigUInt(0xabcdef))
        XCTAssertEqual(EthereumQuantity.parseUInt256("0X1"), BigUInt(1))
        XCTAssertEqual(EthereumQuantity.parseUInt256("0x00"), BigUInt(0))
        XCTAssertEqual(EthereumQuantity.parseUInt256("0x01"), BigUInt(1))
        XCTAssertEqual(
            EthereumQuantity.parseUInt256("0x0de0b6b3a7640000"),
            BigUInt(1_000_000_000_000_000_000)
        )
        XCTAssertEqual(
            EthereumQuantity.parseUInt256(
                "0x" + String(repeating: "0", count: 64) + "1"
            ),
            BigUInt(1)
        )
        XCTAssertNil(EthereumQuantity.parseUInt256("abcdef"))
        XCTAssertEqual(
            EthereumQuantity.parseUInt256(
                "aBcDeF",
                allowPrefixless: true
            ),
            BigUInt(0xabcdef)
        )
        XCTAssertEqual(
            EthereumQuantity.parseUInt256(
                "01",
                allowPrefixless: true
            ),
            BigUInt(1)
        )
        XCTAssertNil(
            EthereumQuantity.parseUInt256("", allowPrefixless: true)
        )

        for malformed in [
            "",
            "0x",
            "0X",
            "0xg",
            "0xＦ",
            "0xＦ1",
            "0x" + String(repeating: "f", count: 65),
            "0x" + String(repeating: "0", count: 256) + "1",
        ] {
            XCTAssertNil(
                EthereumQuantity.parseUInt256(malformed),
                "Expected malformed quantity to be rejected: \(malformed)"
            )
        }
    }

    func testEthereumTransactionValidatesPresentGasAndValueQuantities() throws {
        let absent = try XCTUnwrap(ethereumTransfer(parameters: [:]))
        XCTAssertNil(absent.gas)
        XCTAssertEqual(absent.value, String.hexPrefix)

        let maximum = "0x" + String(repeating: "F", count: 64)
        let maximumTransaction = try XCTUnwrap(ethereumTransfer(parameters: [
            "gas": maximum,
            "value": maximum,
        ]))
        XCTAssertEqual(maximumTransaction.gas, maximum)
        XCTAssertEqual(maximumTransaction.value, maximum)

        let zero = try XCTUnwrap(ethereumTransfer(parameters: [
            "gas": "0x0",
            "value": "0x0",
        ]))
        XCTAssertEqual(zero.gas, "0x0")
        XCTAssertEqual(zero.value, "0x0")

        for encoded in ["0x00", "0x01", "0X1"] {
            let liberalGas = try XCTUnwrap(
                ethereumTransfer(parameters: ["gas": encoded]),
                "Expected liberal gas encoding to be accepted: \(encoded)"
            )
            XCTAssertEqual(liberalGas.gas, encoded)

            let liberalValue = try XCTUnwrap(
                ethereumTransfer(parameters: ["value": encoded]),
                "Expected liberal value encoding to be accepted: \(encoded)"
            )
            XCTAssertEqual(liberalValue.value, encoded)
        }

        let malformedValues: [Any] = [
            "0x",
            "0xgg",
            1,
            NSNull(),
        ]
        for field in ["gas", "value"] {
            for value in malformedValues {
                XCTAssertEqual(
                    ethereumTransferParsingError(parameters: [field: value]),
                    .invalidParameters,
                    "Expected malformed \(field) to be rejected: \(value)"
                )
            }
        }
    }

    func testEthereumTransactionValidatesOptionalFromAgainstSelectedAccount() throws {
        let selectedAddress =
            "0xabcdefabcdefabcdefabcdefabcdefabcdefabcd"
        let caseVariedAddress =
            "0xABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCD"

        let absent = try XCTUnwrap(
            ethereumTransfer(
                parameters: [:],
                selectedAddress: selectedAddress
            )
        )
        XCTAssertEqual(absent.from, selectedAddress)

        let matching = try XCTUnwrap(
            ethereumTransfer(
                parameters: ["from": selectedAddress],
                selectedAddress: selectedAddress
            )
        )
        XCTAssertEqual(matching.from, selectedAddress)

        let caseVaried = try XCTUnwrap(
            ethereumTransfer(
                parameters: ["from": caseVariedAddress],
                selectedAddress: selectedAddress
            )
        )
        XCTAssertEqual(caseVaried.from, selectedAddress)

        let invalidFromValues: [Any] = [
            "0x0000000000000000000000000000000000000002",
            "0x1",
            NSNull(),
            1,
        ]
        for value in invalidFromValues {
            XCTAssertEqual(
                ethereumTransferParsingError(
                    parameters: ["from": value],
                    selectedAddress: selectedAddress
                ),
                .invalidParameters,
                "Expected invalid from value: \(value)"
            )
        }
    }

    func testEthereumTransactionValidatesOptionalTransactionChainID() {
        XCTAssertNotNil(ethereumTransfer(parameters: [
            "chainId": "0x64",
        ], selectedChainID: "0x64"))
        XCTAssertNil(ethereumTransfer(parameters: [
            "chainId": "0x1",
        ], selectedChainID: "0x64"))
        XCTAssertNotNil(ethereumTransfer(parameters: [
            "chainId": "0x01",
        ], selectedChainID: "0x1"))
        XCTAssertNotNil(ethereumTransfer(parameters: [
            "chainId": "0X1",
        ], selectedChainID: "0x1"))
        XCTAssertNil(ethereumTransfer(parameters: [
            "chainId": 1,
        ], selectedChainID: "0x1"))
    }

    func testEthereumTransactionAccessListPreservesEntryAndStorageKeyOrder() throws {
        let firstAddress = "0x0000000000000000000000000000000000000001"
        let secondAddress = "0x00000000000000000000000000000000000000f0"
        let firstKey = "0x" + String(repeating: "0", count: 63) + "1"
        let secondKey = "0x" + String(repeating: "0", count: 62) + "20"
        let thirdKey = "0x" + String(repeating: "0", count: 61) + "300"

        let transaction = try XCTUnwrap(ethereumTransfer(parameters: [
            "accessList": [
                [
                    "address": firstAddress,
                    "storageKeys": [firstKey, secondKey],
                ],
                [
                    "address": secondAddress,
                    "storageKeys": [thirdKey],
                ],
            ],
        ]))

        XCTAssertEqual(
            transaction.feeIntent,
            .eip1559(maxPriorityFeePerGas: nil, maxFeePerGas: nil)
        )
        XCTAssertEqual(
            transaction.accessList.map(\.addressHexString),
            [firstAddress, secondAddress]
        )
        XCTAssertEqual(
            transaction.accessList.map(\.storageKeyHexStrings),
            [[firstKey, secondKey], [thirdKey]]
        )
    }

    func testEthereumTransactionRejectsMalformedAccessLists() {
        let address = "0x0000000000000000000000000000000000000001"
        let key = "0x" + String(repeating: "0", count: 63) + "1"
        let malformedAccessLists: [Any] = [
            NSNull(),
            ["not an entry"],
            [["storageKeys": [key]]],
            [["address": "0x1", "storageKeys": [key]]],
            [["address": address]],
            [["address": address, "storageKeys": key]],
            [["address": address, "storageKeys": ["0x1"]]],
            [["address": address, "storageKeys": [key, 1]]],
            [[
                "address": String(address.dropFirst(2)),
                "storageKeys": [key],
            ]],
            [[
                "address": "0X" + String(address.dropFirst(2)),
                "storageKeys": [key],
            ]],
            [[
                "address": address,
                "storageKeys": [String(key.dropFirst(2))],
            ]],
            [[
                "address": address,
                "storageKeys": ["0X" + String(key.dropFirst(2))],
            ]],
        ]

        for accessList in malformedAccessLists {
            XCTAssertNil(
                ethereumTransfer(parameters: ["accessList": accessList]),
                "Expected malformed access list to be rejected: \(accessList)"
            )
        }
    }

    func testEthereumContractCreationTransactionParsingRequiresInitcodeWhenDestinationIsMissingOrEmpty() {
        let initcode = "0x6001600055"

        let omittedDestination = ethereumTransaction(parameters: ["data": initcode])
        let nullDestination = ethereumTransaction(parameters: ["to": NSNull(), "data": initcode])
        let emptyDestination = ethereumTransaction(parameters: ["to": "", "data": initcode])

        XCTAssertEqual(omittedDestination?.to, "")
        XCTAssertEqual(omittedDestination?.data, initcode)
        XCTAssertEqual(nullDestination?.to, "")
        XCTAssertEqual(nullDestination?.data, initcode)
        XCTAssertEqual(emptyDestination?.to, "")
        XCTAssertEqual(emptyDestination?.data, initcode)
        XCTAssertEqual(ethereumTransaction(parameters: ["data": "6001600055"])?.to, "")
        XCTAssertEqual(ethereumTransaction(parameters: ["data": "0xABCD"])?.to, "")
        XCTAssertNil(ethereumTransaction(parameters: [:]))
        XCTAssertNil(ethereumTransaction(parameters: ["data": "0x"]))
        XCTAssertNil(ethereumTransaction(parameters: ["data": "0x1"]))
        XCTAssertNil(ethereumTransaction(parameters: ["data": "0X6001"]))
        XCTAssertNil(ethereumTransaction(parameters: ["data": "not hex"]))
        XCTAssertNil(ethereumTransaction(parameters: ["to": NSNull(), "data": "0x"]))
        XCTAssertNil(ethereumTransaction(parameters: ["to": NSNull(), "data": "0xzz"]))
        XCTAssertNil(ethereumTransaction(parameters: ["to": "", "data": "0x"]))
        XCTAssertNil(ethereumTransaction(parameters: ["to": "", "data": "0x123"]))
        XCTAssertNil(ethereumTransaction(parameters: ["to": 0, "data": initcode]))
    }


    func testSolanaSignMessageDecodingUsesWireEncodingNotDisplayEncoding() {
        let encodedHello = "0x68656c6c6f"
        XCTAssertEqual(
            SolanaDappRequestProcessor.decodedSignMessage(
                encodedHello,
                messageEncoding: .hex
            ),
            Data("hello".utf8)
        )
        XCTAssertEqual(
            SolanaDappRequestProcessor.decodedSignMessage(
                "hello",
                messageEncoding: .utf8
            ),
            Data("hello".utf8)
        )
        XCTAssertEqual(
            SolanaDappRequestProcessor.decodedSignMessage(
                "dead",
                messageEncoding: .utf8
            ),
            Data("dead".utf8)
        )
        XCTAssertNil(
            SolanaDappRequestProcessor.decodedSignMessage(
                "hello",
                messageEncoding: .hex
            )
        )
        XCTAssertEqual(solanaSignMessageEncoding(display: "utf8", messageEncoding: "hex"), .hex)
        XCTAssertEqual(solanaSignMessageEncoding(display: "utf8", messageEncoding: nil), .utf8)
        XCTAssertNil(solanaSignMessageEncoding(display: "utf8", messageEncoding: "base58"))
    }

    private func ethereumTransfer(
        parameters: [String: Any],
        selectedChainID: String = "0x1",
        selectedAddress: String =
            "0x0000000000000000000000000000000000000001"
    ) -> TransactionDraft? {
        var transferParameters: [String: Any] = [
            "to": "0x0000000000000000000000000000000000000002",
        ]
        transferParameters.merge(parameters) { _, newValue in newValue }
        return ethereumTransaction(
            parameters: transferParameters,
            selectedChainID: selectedChainID,
            selectedAddress: selectedAddress
        )
    }

    private func ethereumTransferParsingError(
        parameters: [String: Any],
        selectedChainID: String = "0x1",
        selectedAddress: String =
            "0x0000000000000000000000000000000000000001"
    ) -> TransactionParsingError? {
        var transferParameters: [String: Any] = [
            "to": "0x0000000000000000000000000000000000000002",
        ]
        transferParameters.merge(parameters) { _, newValue in newValue }
        return ethereumTransactionParsingError(
            parameters: transferParameters,
            selectedChainID: selectedChainID,
            selectedAddress: selectedAddress
        )
    }

    private func ethereumTransactionParsingError(
        parameters: [String: Any],
        selectedChainID: String = "0x1",
        selectedAddress: String =
            "0x0000000000000000000000000000000000000001"
    ) -> TransactionParsingError? {
        switch ethereumRequest(
            parameters: parameters,
            selectedChainID: selectedChainID,
            selectedAddress: selectedAddress
        ).transactionParsingResult {
        case .success:
            return nil
        case .failure(let error):
            return error
        }
    }

    private func ethereumTransaction(
        parameters: [String: Any],
        selectedChainID: String = "0x1",
        selectedAddress: String =
            "0x0000000000000000000000000000000000000001"
    ) -> TransactionDraft? {
        try? ethereumRequest(
            parameters: parameters,
            selectedChainID: selectedChainID,
            selectedAddress: selectedAddress
        ).transactionParsingResult.get()
    }

    private func ethereumRequest(
        parameters: [String: Any],
        selectedChainID: String = "0x1",
        selectedAddress: String =
            "0x0000000000000000000000000000000000000001"
    ) -> SafariRequest.Ethereum {
        let json: [String: Any] = [
            "address": selectedAddress,
            "chainId": selectedChainID,
            "object": parameters,
        ]
        guard let request = SafariRequest.Ethereum(
            name: "signTransaction",
            json: json
        ) else {
            preconditionFailure("Invalid Ethereum request fixture")
        }
        return request
    }

    private func solanaSignMessageEncoding(display: String?,
                                           messageEncoding: String?) -> SafariRequest.Solana.MessageEncoding? {
        var params: [String: Any] = [:]
        if let display {
            params["display"] = display
        }
        if let messageEncoding {
            params["messageEncoding"] = messageEncoding
        }

        let json: [String: Any] = [
            "publicKey": "4vJ9JU1bJJE96FWSJKvHsmmFADCg4gpZQff4P3bkLKi",
            "object": [
                "params": params,
            ],
        ]
        return SafariRequest.Solana(name: "signMessage", json: json)?.signMessageEncoding
    }

    func testSwitchAccountPreselectionPreservesExactNativeGrantForDuplicateAddresses() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let first = SpecificWalletAccount(walletId: "first", account: account)
            let granted = SpecificWalletAccount(walletId: "second", account: account)
            let binding = try await switchAccountBinding(accounts: [WalletAccountDescriptor(walletID: granted.walletId, account: account)])
            let catalog = WalletReviewCatalog(
                identity: WalletCatalogIdentity(generation: nil, catalogData: Data()),
                orderedAccounts: [first, granted]
            )
            guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
              case .switchAccount(let action) = actionIntent.action else {
                return XCTFail("Expected manual account selection")
            }
            XCTAssertEqual(action.selectedAccounts, [granted])
        }
    }

    func testSwitchAccountDoesNotSubstituteDuplicateForUnavailableExactGrant() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        for coin in [WalletCoin.ethereum, .solana] {
            let account = processorAccount(privateKey: key, coin: coin)
            let binding = try await switchAccountBinding(accounts: [WalletAccountDescriptor(walletID: "removed", account: account)])
            guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(
                binding, catalog: processorCatalog(accounts: [account])
            ),
              case .switchAccount(let action) = actionIntent.action else { return XCTFail("Expected manual account selection") }
            XCTAssertTrue(action.selectedAccounts.isEmpty)
            XCTAssertEqual(action.initiallyConnectedProviders, [coin.correspondingInpageProvider])
        }
    }

    func testSwitchAccountKeepsHiddenGrantUnlessReplacedOrExplicitlyDisconnected() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let eth = WalletAccountDescriptor(walletID: "eth", account: processorAccount(privateKey: key, coin: .ethereum))
        let sol = WalletAccountDescriptor(walletID: "sol", account: processorAccount(privateKey: key, coin: .solana))
        let network = try XCTUnwrap(AuthorityTestNetworks.withChainIdHex("0xa"))
        let binding = try await switchAccountBinding(accounts: [eth, sol])
        for (visible, hidden) in [(eth, sol), (sol, eth)] {
            let replacement = SpecificWalletAccount(walletId: "replacement", account: hidden.account)
            let catalog = WalletReviewCatalog(
                identity: .init(generation: nil, catalogData: Data()),
                orderedAccounts: [visible.specificAccount, replacement],
                knownAccounts: [eth, sol, WalletAccountDescriptor(walletID: replacement.walletId, account: replacement.account)]
            )
            guard case .approval(let intent) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
                  case .switchAccount(let action) = intent.action else { return XCTFail("Expected account selection") }
            XCTAssertEqual(action.selectedAccounts, [visible.specificAccount])
            func response(_ accounts: [SpecificWalletAccount]) -> ResponseToExtension {
                DappRequestProcessor.accountSelectionResponse(request: binding.request, action: action,
                    selection: .init(accounts: accounts, network: accounts.contains { $0.account.coin == .ethereum } ? network : nil))
            }
            let selected = response([visible.specificAccount])
            XCTAssertEqual(selected.mutation, .accounts([visible.coin == .ethereum
                ? .ethereum(address: eth.normalizedAddress, chainId: "0xa") : .solana(publicKey: sol.normalizedAddress)]))
            let replaced = response([replacement])
            XCTAssertEqual(replaced.approvedAccounts.map(\.walletID), [replacement.walletId])
            guard case .accounts(let changes) = replaced.mutation else { return XCTFail("Expected replacement") }
            XCTAssertEqual(changes.count, 2)
            XCTAssertTrue(changes.contains(visible.coin == .ethereum ? .disconnectEthereum : .disconnectSolana))
            guard case .accounts(let updates) = response([]).mutation else { return XCTFail("Expected disconnect") }
            XCTAssertEqual(updates.count, 2)
            XCTAssertTrue(updates.contains(.disconnectEthereum))
            XCTAssertTrue(updates.contains(.disconnectSolana))
        }
    }

    func testDisconnectedSwitchAccountStillSuggestsDefaultAccount() async throws {
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        let account = processorAccount(privateKey: key, coin: .ethereum)
        guard case .approval(let actionIntent) = await requestProcessorForTesting().prepare(
            try await switchAccountBinding(), catalog: processorCatalog(accounts: [account])
        ),
              case .switchAccount(let action) = actionIntent.action else { return XCTFail("Expected manual account selection") }
        XCTAssertEqual(action.selectedAccounts, [SpecificWalletAccount(walletId: "wallet", account: account)])
        XCTAssertTrue(action.initiallyConnectedProviders.isEmpty)
    }

    private func switchAccountBinding(
        accounts: [WalletAccountDescriptor] = [],
        chainID: String = "0x1"
    ) async throws -> ExtensionBridge.RequestBinding {
        let fixture = try ApprovedExecutionTestFixture()
        let network = try XCTUnwrap(AuthorityTestNetworks.withChainIdHex(chainID))
        for account in accounts {
            try fixture.establishGrant(account, network: network)
        }
        if chainID != "0x1", !accounts.contains(where: { $0.coin == .ethereum }) {
            let chainSwitch = try fixture.enqueue(
                id: 2, name: "switchEthereumChain", provider: .ethereum,
                body: ["address": "", "chainId": "0x1", "object": ["chainId": chainID]]
            )
            let completion = await ExtensionBridge(store: fixture.store).completeImmediate(
                handle: chainSwitch.handle, resolution: .ethereumChain(chainID)
            )
            XCTAssertEqual(completion, .persisted)
        }
        let snapshot = try fixture.enqueue(id: 1, name: "switchAccount", provider: .unknown, body: [:])
        return try XCTUnwrap(snapshot.requestBinding)
    }

    func testExistingCustomChainAdditionRequiresMatchingDefinition() throws {
        let approvedNetwork = approvedEthereumNetwork()
        let resolvedNetwork = try XCTUnwrap(
            resolvedEthereumNetworkResolution().resolvedNetwork
        )
        var comparisonCallCount = 0

        XCTAssertTrue(EthereumDappRequestProcessor.existingChainAdditionMatches(
            approvedNetwork: approvedNetwork,
            resolvedNetwork: resolvedNetwork,
            customDefinitionResult: { network in
                comparisonCallCount += 1
                XCTAssertEqual(network.chainId, approvedNetwork.chainId)
                return .matching
            }
        ))
        XCTAssertFalse(EthereumDappRequestProcessor.existingChainAdditionMatches(
            approvedNetwork: approvedNetwork,
            resolvedNetwork: resolvedNetwork,
            customDefinitionResult: { _ in .conflict }
        ))
        XCTAssertFalse(EthereumDappRequestProcessor.existingChainAdditionMatches(
            approvedNetwork: approvedNetwork,
            resolvedNetwork: resolvedNetwork,
            customDefinitionResult: { _ in .unavailable }
        ))
        XCTAssertEqual(comparisonCallCount, 1)

        let catalogNetwork = try XCTUnwrap(
            resolvedEthereumNetworkResolution(source: .alchemy).resolvedNetwork
        )
        XCTAssertTrue(EthereumDappRequestProcessor.existingChainAdditionMatches(
            approvedNetwork: approvedNetwork,
            resolvedNetwork: catalogNetwork,
            customDefinitionResult: { _ in
                XCTFail("Catalog networks must not read custom definitions")
                return .conflict
            }
        ))
    }

    func testExistingCustomChainAdditionMatchesOnlyThePreferredEndpoint() throws {
        var approvedNetwork = approvedEthereumNetwork()
        approvedNetwork.rpcUrls = ["http://localhost:8545", "https://custom.example"]
        let resolvedNetwork = try XCTUnwrap(
            resolvedEthereumNetworkResolution().resolvedNetwork
        )

        XCTAssertTrue(EthereumDappRequestProcessor.existingChainAdditionMatches(
            approvedNetwork: approvedNetwork,
            resolvedNetwork: resolvedNetwork,
            customDefinitionResult: { network in
                XCTAssertEqual(network.rpcUrls, ["https://custom.example"])
                return .matching
            }
        ))
    }

    func testPopupOnlySubjectsDecodeOnlyWithoutWebPageFields() throws {
        let popupMessage: [String: Any] = [
            "id": 42,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "subject": "approveRequest",
            "requestToken": "00000000-0000-0000-0000-000000000001",
            "reviewToken": "00000000-0000-0000-0000-000000000002",
            "payload": [:],
        ]
        XCTAssertNoThrow(try decodeInternalRequest(popupMessage))
        var withoutReviewToken = popupMessage
        withoutReviewToken.removeValue(forKey: "reviewToken")
        XCTAssertThrowsError(try decodeInternalRequest(withoutReviewToken))

        for field in [
            "host",
            "name",
            "unexpected",
            "enqueueAttempt",
            "admissionDeadline",
            "configurationKey",
            "body",
            "chainId",
        ] {
            var smuggled = popupMessage
            smuggled[field] = "evil.example"
            XCTAssertThrowsError(try decodeInternalRequest(smuggled))
        }
    }

    func testApprovalReadAndRetryDecodeOnlyTokenBoundIdentity() throws {
        for subject in ["getApprovalState", "retryApproval"] {
            let message: [String: Any] = [
                "id": 42,
                "workflowVersion": ExtensionBridge.workflowVersion,
                "subject": subject,
                "requestToken": "00000000-0000-0000-0000-000000000001",
            ]
            let request = try decodeInternalRequest(message)
            XCTAssertEqual(request.id, 42)
            switch request.command {
            case .popup(.getApprovalState(let identity, let accountPage, let networkPage, let messagePage)):
                XCTAssertEqual(subject, "getApprovalState")
                XCTAssertEqual(accountPage, 0)
                XCTAssertEqual(networkPage, 0)
                XCTAssertEqual(messagePage, 0)
                XCTAssertNil(identity.reviewToken)
            case .popup(.retryApproval(let identity)):
                XCTAssertEqual(subject, "retryApproval")
                XCTAssertNil(identity.reviewToken)
            default:
                XCTFail("Expected the requested popup command")
            }
            for field: (String, Any) in [
                ("payload", ["mode": "full"]),
                ("payload", ["mode": "poll"]),
                ("payload", [:]),
                ("host", "example.com"),
            ] {
                var invalid = message
                invalid[field.0] = field.1
                XCTAssertThrowsError(try decodeInternalRequest(invalid))
            }
            var reviewed = message
            reviewed["reviewToken"] = "00000000-0000-0000-0000-000000000002"
            if subject == "getApprovalState" {
                XCTAssertNoThrow(try decodeInternalRequest(reviewed))
            } else {
                XCTAssertThrowsError(try decodeInternalRequest(reviewed))
            }
            for token: Any in [NSNull(), "invalid", ""] {
                var invalid = message
                invalid["requestToken"] = token
                XCTAssertThrowsError(try decodeInternalRequest(invalid))
            }
        }
    }

    func testApprovalReadDecodesBoundedAccountPages() throws {
        var message: [String: Any] = [
            "id": 42, "workflowVersion": ExtensionBridge.workflowVersion, "subject": "getApprovalState",
            "requestToken": "00000000-0000-0000-0000-000000000001",
        ]
        for page in [0, 1, 16_383] {
            message["payload"] = ["accountPage": page]
            guard case .popup(.getApprovalState(_, let decodedPage, let networkPage, let messagePage)) = try decodeInternalRequest(message).command else {
                return XCTFail("Expected account page request")
            }
            XCTAssertEqual(decodedPage, page)
            XCTAssertEqual(networkPage, 0)
            XCTAssertEqual(messagePage, 0)
        }
        for page: Any in [-1, 16_384, 0.5, true, "1", NSNull()] {
            message["payload"] = ["accountPage": page]
            XCTAssertThrowsError(try decodeInternalRequest(message))
        }
    }

    func testApprovalReadDecodesBoundedNetworkPages() throws {
        var message: [String: Any] = [
            "id": 42, "workflowVersion": ExtensionBridge.workflowVersion, "subject": "getApprovalState",
            "requestToken": "00000000-0000-0000-0000-000000000001",
        ]
        for page in [0, 1, 9_007_199_254_740_990] {
            message["payload"] = ["accountPage": 3, "networkPage": page]
            guard case .popup(.getApprovalState(_, let accountPage, let networkPage, let messagePage)) = try decodeInternalRequest(message).command else {
                return XCTFail("Expected network page request")
            }
            XCTAssertEqual(accountPage, 3)
            XCTAssertEqual(networkPage, page)
            XCTAssertEqual(messagePage, 0)
        }
        for page: Any in [-1, 9_007_199_254_740_991, 0.5, true, "1", NSNull()] {
            message["payload"] = ["accountPage": 0, "networkPage": page]
            XCTAssertThrowsError(try decodeInternalRequest(message))
        }
    }

    func testApprovalReadDecodesBoundedMessagePagesAndReviewIdentity() throws {
        let reviewToken = UUID()
        var message: [String: Any] = [
            "id": 42, "workflowVersion": ExtensionBridge.workflowVersion, "subject": "getApprovalState",
            "requestToken": "00000000-0000-0000-0000-000000000001",
            "reviewToken": reviewToken.uuidString.lowercased(),
        ]
        for page in [0, 1, 9_007_199_254_740_990] {
            message["payload"] = ["accountPage": 0, "messagePage": page]
            guard case .popup(.getApprovalState(let identity, let accountPage, let networkPage, let messagePage)) = try decodeInternalRequest(message).command else {
                return XCTFail("Expected message page request")
            }
            XCTAssertEqual(identity.reviewToken, reviewToken)
            XCTAssertEqual(accountPage, 0)
            XCTAssertEqual(networkPage, 0)
            XCTAssertEqual(messagePage, page)
        }
        for page: Any in [-1, 9_007_199_254_740_991, 0.5, true, "1", NSNull()] {
            message["payload"] = ["accountPage": 0, "messagePage": page]
            XCTAssertThrowsError(try decodeInternalRequest(message))
        }
        message["payload"] = ["accountPage": 0, "messagePage": 1]
        for token: Any in ["invalid", "", NSNull(), 1] {
            message["reviewToken"] = token
            XCTAssertThrowsError(try decodeInternalRequest(message))
        }
    }

    func testNativeAuthorityEffectsNeverCrossResponseWire() throws {
        let request = try ethereumRequest(method: "requestAccounts")
        let descriptor = WalletAccountDescriptor(
            walletID: "wallet", coin: .ethereum,
            normalizedAddress: "0x0000000000000000000000000000000000000001",
            derivationPath: "m/44'/60'/0'/0/0"
        )
        let response = ResponseToExtension(
            for: request,
            payload: .result(.strings([descriptor.normalizedAddress])),
            mutation: .accounts([.ethereum(address: descriptor.normalizedAddress, chainId: "0x1")]),
            approvedAccounts: [descriptor]
        )
        XCTAssertNotNil(response.mutation)
        XCTAssertEqual(response.approvedAccounts, [descriptor])
        XCTAssertNil(response.json(messages: .testingEnglish)["mutation"])
        XCTAssertNil(response.json(messages: .testingEnglish)["approvedAccounts"])
        for field in ["mutation", "approvedAccounts"] {
            var injected = response.json(messages: .testingEnglish)
            injected[field] = ["kind": "accounts"]
            XCTAssertNil(ResponseToExtension(json: injected))
        }
    }

    func testNativeResponsesMatchSharedJavaScriptContract() throws {
        let fixtures = try XCTUnwrap(JSONSerialization.jsonObject(with: RuntimeTestResources.nativeResponseFixture()) as? [String: [[String: Any]]])
        for fixture in try XCTUnwrap(fixtures["valid"]) {
            let name = try XCTUnwrap(fixture["name"] as? String)
            let json = try XCTUnwrap(fixture["response"] as? [String: Any])
            let response = try XCTUnwrap(ResponseToExtension(json: json), name)
            XCTAssertEqual(response.json(messages: .testingEnglish) as NSDictionary, json as NSDictionary, name)
        }
        for fixture in try XCTUnwrap(fixtures["invalid"]) {
            let name = try XCTUnwrap(fixture["name"] as? String)
            let json = try XCTUnwrap(fixture["response"] as? [String: Any])
            XCTAssertNil(ResponseToExtension(json: json), name)
        }
    }

    func testBackgroundOperationLeavesMainActor() async {
        let ranOnMainThread = await Task { @MainActor in
            await awaitBackgroundOperation { Thread.isMainThread }
        }.value
        XCTAssertEqual(ranOnMainThread, false)
    }

    func testBackgroundOperationDoesNotStartAfterPriorCancellation() async {
        let value = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await awaitBackgroundOperation { true }
        }.value
        XCTAssertNil(value)
    }

    func testPopupOnlySubjectsRefuseNonObjects() {
        XCTAssertThrowsError(try decodeInternalRequest([
            ["subject": "getApprovalState", "id": 42],
        ]))
        XCTAssertThrowsError(try decodeInternalRequest("rejectRequest"))
    }

    func testResponsePollingIsWorkerOwnedWhileRPCRemainsPageOwned() throws {
        let responseMessage: [String: Any] = [
            "subject": "pollResponse",
            "id": 42,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "configurationKey": "wallet.example",
            "requestToken": "00000000-0000-0000-0000-000000000001",
            "maintenance": "none",
        ]
        let responseRequest = try decodeInternalRequest(responseMessage)
        guard case .worker(.pollResponse(let identity)) = responseRequest.command else {
            return XCTFail("expected worker response poll")
        }
        XCTAssertEqual(identity.response.configurationKey, "wallet.example")
        XCTAssertEqual(identity.response.token.rawValue, "00000000-0000-0000-0000-000000000001")
        XCTAssertEqual(identity.maintenance, .none)
        for field in ["executionDeadline", "revisions"] {
            var malformed = responseMessage
            malformed[field] = field == "revisions" ? ["ethereum": 0, "solana": 0] : 1_700_000_160_000
            XCTAssertThrowsError(try decodeInternalRequest(malformed))
        }

        let rpcMessage: [String: Any] = [
            "subject": "rpc",
            "id": 42,
            "workflowVersion": ExtensionBridge.workflowVersion,
            "body": "{}",
            "chainId": "0x1",
        ]
        guard case .page(.rpc(let body, let chainId)) = try decodeInternalRequest(rpcMessage).command else {
            return XCTFail("expected page RPC")
        }
        XCTAssertEqual(body, "{}")
        XCTAssertEqual(chainId, "0x1")
    }

    private func decodeInternalRequest(_ value: Any) throws -> InternalSafariRequest {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed]
        )
        return try JSONDecoder().decode(InternalSafariRequest.self, from: data)
    }

    private func resolvedEthereumNetworkResolution(
        source: RPCSource = .custom,
        nativeCurrencyDecimals: Int = 18
    ) -> EthereumNetworkResolution {
        let rpcURL = URL(string: "https://custom.example")!
        let network = EthereumNetwork(
            chainId: 64_240,
            name: "Custom",
            symbol: "CUSTOM",
            nativeCurrencyDecimals: nativeCurrencyDecimals,
            rpcEndpoint: .unauthenticated(rpcURL),
            isTestnet: false,
            mightShowPrice: false,
            explorer: nil
        )
        return .resolved(
            ResolvedEthereumNetwork(network: network, source: source)
        )
    }

    private func approvedEthereumNetwork() -> EthereumNetworkFromDapp {
        return EthereumNetworkFromDapp(
            chainId: String.hex(64_240, withPrefix: true),
            rpcUrls: ["https://custom.example"],
            blockExplorerUrls: [],
            nativeCurrency: EthereumNetworkFromDapp.Currency(
                decimals: 18,
                name: "Custom Coin",
                symbol: "CUSTOM"
            ),
            chainName: "Custom"
        )
    }

}

private func processorCatalog(accounts: [WalletAccount]) -> WalletReviewCatalog {
    WalletReviewCatalog(
        identity: WalletCatalogIdentity(generation: nil, catalogData: Data()),
        orderedAccounts: accounts.map { SpecificWalletAccount(walletId: "wallet", account: $0) }
    )
}

@MainActor
private final class ProcessorWalletSigner: WalletSigning {
    nonisolated func invalidate() {}
    private let result: Result<WalletSigningOutput, WalletSigningFailure>?
    private let privateKey: WalletPrivateKey?
    var permit: ExtensionBridge.ApprovedExecutionPermit?
    private(set) var signCalls = 0
    var beforeResult: (() async -> Void)?

    init(result: Result<WalletSigningOutput, WalletSigningFailure>? = nil, privateKey: WalletPrivateKey? = nil) {
        self.result = result
        self.privateKey = privateKey
    }

    func sign() async -> Result<WalletSigningOutput, WalletSigningFailure> {
        signCalls += 1
        let result: Result<WalletSigningOutput, WalletSigningFailure>
        if let supplied = self.result {
            result = supplied
        } else if let permit {
            do {
                result = .success(try await walletSigningOutputForTesting(permit: permit, privateKey: privateKey))
            } catch {
                result = .failure(error as? WalletSigningFailure ?? .failedToSign)
            }
        } else {
            result = .failure(.authorizationUnavailable)
        }
        await beforeResult?()
        return result
    }
}

@MainActor
private final class ProcessorBroadcastSender: SignedTransactionBroadcasting {
    private(set) var sends = 0
    private(set) var solanaSettings: (cluster: Solana.Cluster, options: Solana.PreparedSendOptions)?

    func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
        sends += 1
        switch request {
        case .ethereum(let signed, _, _):
            return EthereumSigner.transactionHash(signedTransaction: signed).map(BroadcastResult.accepted)
                ?? .submissionUnknown(.ethereum(.transport))
        case .solana(let signed, _, let cluster, _, let options, _):
            solanaSettings = (cluster, options)
            return SolanaSigner.transactionSignature(signedTransaction: signed).map(BroadcastResult.accepted)
                ?? .rejected(.solana(.invalidMessage))
        }
    }
}

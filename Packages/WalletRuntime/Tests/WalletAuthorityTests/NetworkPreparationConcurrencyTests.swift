import Foundation
import Synchronization
import XCTest
import WalletDomain
import WalletRuntimeTestSupport
@testable import WalletAuthority

@MainActor
final class NetworkPreparationConcurrencyTests: XCTestCase {
    func testTransactionParsingIsReusedWhileCatalogContinuationRefreshesNetwork() async throws {
        let (binding, catalog) = try transactionFixture()
        let network = try XCTUnwrap(networkSnapshot().entriesByChainId[1]?.resolvedNetwork)
        let replacement = try XCTUnwrap(networkSnapshot(rpcURL: "https://replacement.example/rpc").entriesByChainId[1]?.resolvedNetwork)
        let networkState = Mutex((network: network, reads: 0))
        let parsingThreads = Mutex([Bool]())
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in
            networkState.withLock {
                $0.reads += 1
                return .resolved($0.network)
            }
        }, ethereumTransactionParsing: { body in
            parsingThreads.withLock { $0.append(Thread.isMainThread) }
            return body.transactionParsingResult
        })
        guard case .needsCatalog(let resume) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("Expected deferred wallet catalog resolution")
        }
        XCTAssertEqual(parsingThreads.withLock { $0 }, [false])
        networkState.withLock { $0.network = replacement }
        guard case .approval(let intent) = await resume(catalog),
              case .approveTransaction(let action) = intent.action else {
            return XCTFail("Expected the parsed transaction with the current network")
        }
        XCTAssertEqual(action.resolvedNetwork, replacement)
        let emptyCatalog = WalletReviewCatalog(identity: catalog.identity, orderedAccounts: [])
        guard case .immediate(.failure(let error)) = await resume(emptyCatalog) else {
            return XCTFail("Reusing the parsed transaction must still check current account availability")
        }
        XCTAssertEqual(error.code, 4100)
        XCTAssertEqual(parsingThreads.withLock { $0 }, [false])
        XCTAssertEqual(networkState.withLock { $0.reads }, 3)
        guard case .approval = await processor.prepare(binding, catalog: catalog) else {
            return XCTFail("Expected an independent preparation of the request")
        }
        XCTAssertEqual(parsingThreads.withLock { $0 }, [false, false])
    }

    func testPreparedTransactionParsingFailurePrecedesNetworkAndCatalogReads() async throws {
        let (binding, catalog) = try transactionFixture()
        let parsingThreads = Mutex([Bool]())
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in
            XCTFail("A parsing failure must not resolve a network")
            return .unavailable
        }, ethereumTransactionParsing: { _ in
            parsingThreads.withLock { $0.append(Thread.isMainThread) }
            return .failure(.unsupportedTransactionType)
        })
        let preparation = await processor.prepare(binding, loadingCatalog: {
            XCTFail("A parsing failure must not load the wallet catalog")
            return catalog
        })
        guard case .prepared(.immediate(.failure(let error)), nil) = preparation else {
            return XCTFail("Expected the original prepared parsing failure")
        }
        XCTAssertEqual(error.code, 4200)
        XCTAssertEqual(parsingThreads.withLock { $0 }, [false])
    }

    func testOverlappingApprovalResolutionsWaitForHealthyCacheReader() async throws {
        let (selectionConsent, selectionCatalog) = try await approvalFixture(transaction: false)
        let (transactionConsent, transactionCatalog) = try await approvalFixture(transaction: true)
        let gate = NetworkReadGate(entered: expectation(description: "First approval refresh started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let secondStarted = expectation(description: "Second approval refresh started")
        let completedBeforeRelease = expectation(description: "Refresh completed while another reader held the cache")
        completedBeforeRelease.isInverted = true
        let refreshes = Mutex(0)
        var dependencies = cacheDependencies(cache)
        dependencies.freshCustomSnapshotAsync = {
            if refreshes.withLock({ $0 += 1; return $0 }) == 2 { secondStarted.fulfill() }
            let result = await cache.refreshSnapshotWhenAvailable()
            if !gate.finished { completedBeforeRelease.fulfill() }
            return result
        }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
        let selection = Task {
            await DappApprovalResolver.resolve(selectionConsent, refreshWalletCatalog: { selectionCatalog },
                networkResolver: composition.resolveApprovalNetwork, customDefinitionResult: composition.compareCustomNetwork)
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        let transaction = Task {
            await DappApprovalResolver.resolve(transactionConsent, refreshWalletCatalog: { transactionCatalog },
                networkResolver: composition.resolveApprovalNetwork, customDefinitionResult: composition.compareCustomNetwork)
        }
        await fulfillment(of: [secondStarted], timeout: 2)
        await fulfillment(of: [completedBeforeRelease], timeout: 0.05)
        XCTAssertFalse(gate.finished)
        gate.release.signal()
        let selectionResult = await selection.value
        let transactionResult = await transaction.value
        guard case .approved = selectionResult, case .approved = transactionResult else {
            return XCTFail("Concurrent healthy refreshes must not require another review")
        }
        XCTAssertEqual(gate.mainThreadReads, [false, false, false, false])
    }

    func testCancellingContendedApprovalRefreshDoesNotCancelActiveReader() async {
        let gate = NetworkReadGate(entered: expectation(description: "Active refresh started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let secondStarted = expectation(description: "Waiting refresh started")
        let completedBeforeCancellation = expectation(description: "Contended refresh completed before cancellation")
        completedBeforeCancellation.isInverted = true
        let refreshes = Mutex(0)
        var dependencies = cacheDependencies(cache)
        dependencies.freshCustomSnapshotAsync = {
            let read = refreshes.withLock { $0 += 1; return $0 }
            if read == 2 { secondStarted.fulfill() }
            let result = await cache.refreshSnapshotWhenAvailable()
            if read == 2, !Task.isCancelled { completedBeforeCancellation.fulfill() }
            return result
        }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
        let active = Task { await composition.resolveApprovalNetwork(1) }
        await fulfillment(of: [gate.entered], timeout: 2)
        let waiting = Task { await composition.resolveApprovalNetwork(1) }
        await fulfillment(of: [secondStarted], timeout: 2)
        await fulfillment(of: [completedBeforeCancellation], timeout: 0.05)
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertEqual(cancelled, .unavailable)
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false])
        gate.release.signal()
        guard case .resolved = await active.value else { return XCTFail("The active reader must remain usable") }
        guard case .resolved = await composition.resolveApprovalNetwork(1) else {
            return XCTFail("A cancelled waiter must not strand the cache lock")
        }
        XCTAssertEqual(gate.mainThreadReads, [false, false])
    }

    func testAsyncApprovalRefreshKeepsActualStorageUnavailabilityRetryable() async throws {
        let (consent, catalog) = try await approvalFixture(transaction: true)
        let loaded = networkSnapshot()
        let result = Mutex(CustomNetworkSnapshotLoadResult.loaded(loaded))
        let reads = Mutex([Bool]())
        let cache = CustomNetworkCache(loader: {
            reads.withLock { $0.append(Thread.isMainThread) }
            return result.withLock { $0 }
        })
        guard case .loaded = await cache.refreshSnapshotWhenAvailable() else { return XCTFail("Expected a warm cache") }
        result.withLock { $0 = .unavailable }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: cacheDependencies(cache))
        let resolution = await DappApprovalResolver.resolve(consent, refreshWalletCatalog: { catalog },
            networkResolver: composition.resolveApprovalNetwork, customDefinitionResult: composition.compareCustomNetwork)
        guard case .reviewRequired = resolution else {
            return XCTFail("A failed storage read must not reuse the last good snapshot")
        }
        XCTAssertEqual(reads.withLock { $0 }, [false, false])
    }

    func testContendedAsyncRefreshStopsAtDeadline() async {
        let gate = NetworkReadGate(entered: expectation(description: "Refresh holding cache lock"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let active = Task { await cache.refreshSnapshotWhenAvailable() }
        await fulfillment(of: [gate.entered], timeout: 2)
        let expired = await cache.refreshSnapshotWhenAvailable(until: ContinuousClock.now + .milliseconds(50))
        guard case .unavailable = expired else { return XCTFail("A contended refresh must respect its deadline") }
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false])
        gate.release.signal()
        guard case .loaded = await active.value else { return XCTFail("A timed-out waiter must preserve the active reader") }
    }

    func testAsyncRefreshDiscardsInvalidatedSnapshotAndReadsFreshStorage() async {
        let gate = NetworkReadGate(entered: expectation(description: "Invalidated refresh started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let active = Task { await cache.refreshSnapshotWhenAvailable() }
        await fulfillment(of: [gate.entered], timeout: 2)
        cache.invalidate()
        gate.release.signal()
        guard case .unavailable = await active.value else { return XCTFail("An invalidated refresh must be discarded") }
        let replacement = networkSnapshot(rpcURL: "https://replacement.example/rpc")
        gate.replaceSnapshot(replacement)
        guard case .loaded(let refreshed) = await cache.refreshSnapshotWhenAvailable() else {
            return XCTFail("The next approval read must load fresh storage")
        }
        XCTAssertEqual(refreshed.entriesByChainId[1]?.resolvedNetwork, replacement.entriesByChainId[1]?.resolvedNetwork)
        gate.replaceSnapshot(.empty)
        guard case .loaded(let removed) = await cache.refreshSnapshotWhenAvailable() else {
            return XCTFail("Every approval read must refresh storage")
        }
        XCTAssertTrue(removed.orderedEntries.isEmpty)
        XCTAssertEqual(gate.mainThreadReads, [false, false, false])
    }

    func testPopupInitialPreparationWaitsForHealthyCacheReader() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let (binding, catalog) = try transactionFixture(in: fixture)
        let gate = NetworkReadGate(entered: expectation(description: "Competing cache reader started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let started = expectation(description: "Popup preparation requested the contended cache")
        let premature = expectation(description: "Popup returned before the healthy cache reader finished")
        premature.isInverted = true
        let reads = Mutex(0)
        var dependencies = cacheDependencies(cache)
        dependencies.freshCustomSnapshotAsync = {
            if reads.withLock({ $0 += 1; return $0 }) == 1 { started.fulfill() }
            return await cache.refreshSnapshotWhenAvailable()
        }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
        let processor = composition.makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        let popup = PopupApprovalAuthority(
            store: ExtensionBridge(store: fixture.store),
            walletEnvironment: .init(reviewCatalog: { catalog }, unlockWallets: { _, _ in .canceled }),
            loadsTransactionContext: false,
            transactionApprovalOperations: .init(prepare: { _, _, _ in AsyncThrowingStream { $0.finish() } },
                preflight: { _, _ in .unavailable(.init(info: nil, nextBaseFee: nil)) }),
            invalidateNetworkCache: {}, loadNetworkCatalog: composition.loadPopupNetworkCatalog,
            approvalNetworkResolver: composition.resolveApprovalNetwork,
            executionEnvironment: .init(requestProcessor: processor, broadcaster: RejectingBroadcastForTesting()),
            approvalSubjectTitle: { _ in "Approve" }, customDefinitionResult: composition.compareCustomNetwork,
            messages: .testingEnglish
        )
        let command = try InternalSafariRequest(wire: XCTUnwrap(WireProtocol.object(.nativeCommand, value: [
            "id": binding.handle.id, "subject": "getApprovalState", "requestToken": binding.handle.requestToken,
            "workflowVersion": ExtensionBridge.workflowVersion,
        ])))
        let active = Task { await cache.refreshSnapshotWhenAvailable() }
        await fulfillment(of: [gate.entered], timeout: 2)
        let pending = Task {
            let response = await popup.dispatch(request: command, profileIdentifier: nil)
            if !gate.finished { premature.fulfill() }
            return response
        }
        await fulfillment(of: [started], timeout: 2)
        await fulfillment(of: [premature], timeout: 0.05)
        gate.release.signal()
        guard case .loaded = await active.value else { return XCTFail("Expected a healthy competing read") }
        guard case .command(.ok, let state) = await pending.value, let state,
              case .review(let review) = state.content,
              case .approveTransaction(let action, _) = review.content else {
            return XCTFail("Initial popup preparation must return review without requiring Retry")
        }
        XCTAssertEqual(action.resolvedNetwork, networkSnapshot().entriesByChainId[1]?.resolvedNetwork)
        XCTAssertEqual(gate.mainThreadReads, [false, false, false])
    }

    func testContendedCatalogContinuationUsesFreshNetworkAfterWaiting() async throws {
        let (binding, catalog) = try transactionFixture()
        let gate = NetworkReadGate(entered: expectation(description: "Competing refresh started"),
                                  snapshot: networkSnapshot(), blockingCall: 2)
        defer { gate.release.signal() }
        let cache = CustomNetworkCache(loader: gate.read)
        let started = expectation(description: "Catalog continuation requested the contended cache")
        let premature = expectation(description: "Catalog continuation completed while the cache was busy")
        premature.isInverted = true
        let reads = Mutex(0)
        var dependencies = cacheDependencies(cache)
        dependencies.freshCustomSnapshotAsync = {
            if reads.withLock({ $0 += 1; return $0 }) == 2 { started.fulfill() }
            return await cache.refreshSnapshotWhenAvailable()
        }
        let processor = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
            .makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        guard case .needsCatalog(let resume) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("Expected deferred catalog preparation")
        }
        let active = Task { await cache.refreshSnapshotWhenAvailable() }
        await fulfillment(of: [gate.entered], timeout: 2)
        let pending = Task {
            let preparation = await resume(catalog)
            if !gate.finished { premature.fulfill() }
            return preparation
        }
        await fulfillment(of: [started], timeout: 2)
        await fulfillment(of: [premature], timeout: 0.05)
        let replacement = networkSnapshot(rpcURL: "https://replacement.example/rpc")
        gate.replaceSnapshot(replacement)
        gate.release.signal()
        guard case .loaded = await active.value else { return XCTFail("Expected a healthy competing refresh") }
        guard case .approval(let intent) = await pending.value,
              case .approveTransaction(let action) = intent.action else {
            return XCTFail("The catalog continuation must wait for fresh network storage")
        }
        XCTAssertEqual(action.resolvedNetwork, replacement.entriesByChainId[1]?.resolvedNetwork)
        XCTAssertEqual(gate.mainThreadReads, [false, false, false])
    }

    func testCancelledContendedPreparationDiscardsLateNetwork() async throws {
        for resumesCatalog in [false, true] {
            let (binding, catalog) = try transactionFixture()
            let waitingRead = resumesCatalog ? 2 : 1
            let gate = NetworkReadGate(entered: expectation(description: "Competing cache read suspended"),
                                      snapshot: networkSnapshot(), blockingCall: waitingRead)
            defer { gate.release.signal() }
            let cache = CustomNetworkCache(loader: gate.read)
            let started = expectation(description: "Preparation began waiting for cache")
            let reads = Mutex(0)
            var dependencies = cacheDependencies(cache)
            dependencies.freshCustomSnapshotAsync = {
                if reads.withLock({ $0 += 1; return $0 }) == waitingRead { started.fulfill() }
                return await cache.refreshSnapshotWhenAvailable()
            }
            let processor = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
                .makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
            let prepare: @MainActor () async -> DappRequestPreparation
            if resumesCatalog {
                guard case .needsCatalog(let resume) = await processor.prepare(binding, catalog: nil) else {
                    return XCTFail("Expected deferred catalog preparation")
                }
                prepare = { await resume(catalog) }
            } else {
                prepare = { await processor.prepare(binding, catalog: catalog) }
            }
            let active = Task { await cache.refreshSnapshotWhenAvailable() }
            await fulfillment(of: [gate.entered], timeout: 2)
            let pending = Task { await prepare() }
            await fulfillment(of: [started], timeout: 2)
            pending.cancel()
            guard case .unavailable = await pending.value else {
                return XCTFail("Cancelled cache wait must not produce a review")
            }
            XCTAssertFalse(gate.finished)
            XCTAssertEqual(gate.mainThreadReads.count, waitingRead)
            gate.release.signal()
            guard case .loaded = await active.value else { return XCTFail("Cancellation must preserve the active reader") }
            guard case .approval = await processor.prepare(binding, catalog: catalog) else {
                return XCTFail("A cancelled preparation must leave the cache usable")
            }
            XCTAssertEqual(gate.mainThreadReads, Array(repeating: false, count: waitingRead + 1))
        }
    }

    func testInitialNetworkReadKeepsMainActorResponsive() async throws {
        let (binding, catalog) = try transactionFixture()
        let gate = NetworkReadGate(entered: expectation(description: "Network read started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let processor = composition(gate: gate).makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        let pending = Task { await processor.prepare(binding, catalog: catalog) }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false])
        gate.release.signal()
        guard case .approval = await pending.value else { return XCTFail("Expected the current transaction review") }
    }

    func testCatalogContinuationReloadsNetworkOffMainActorAndRejectsRemoval() async throws {
        let (binding, catalog) = try transactionFixture()
        let gate = NetworkReadGate(entered: expectation(description: "Continued network read started"),
                                  snapshot: networkSnapshot(), blockingCall: 2)
        defer { gate.release.signal() }
        let processor = composition(gate: gate).makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        guard case .needsCatalog(let resolve) = await processor.prepare(binding, catalog: nil) else {
            return XCTFail("Expected deferred wallet catalog resolution")
        }
        let pending = Task { await resolve(catalog) }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false, false])
        gate.replaceSnapshot(.empty)
        gate.release.signal()
        guard case .immediate(.failure(let error)) = await pending.value else {
            return XCTFail("A removed network must not produce an approval")
        }
        XCTAssertEqual(error, .internalError)
    }

    func testCancelledNetworkReadDiscardsLateSnapshot() async throws {
        let (binding, catalog) = try transactionFixture()
        let gate = NetworkReadGate(entered: expectation(description: "Cancellable network read started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let processor = composition(gate: gate).makeRequestProcessor(solanaEndpoints: AuthorityTestSolanaEndpoints())
        let pending = Task { await processor.prepare(binding, catalog: catalog) }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(gate.finished)
        pending.cancel()
        gate.release.signal()
        guard case .unavailable = await pending.value else {
            return XCTFail("Cancelled network work must not produce an approval")
        }
    }

    func testFinalNetworkReadRechecksAccountsAfterMainActorProgress() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let account = accountDescriptor()
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()),
                                          orderedAccounts: [account.specificAccount])
        let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
        guard case .approval(let intent) = await requestProcessorForTesting().prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog
        ) else { return XCTFail("Expected account selection") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAccounts(
            selection: .init(accounts: [account], ethereumNetwork: networkSnapshot().entriesByChainId[1]?.resolvedNetwork.network), approvedAt: fixture.now
        ))
        let gate = NetworkReadGate(entered: expectation(description: "Final network read started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let composition = composition(gate: gate)
        var currentCatalog = catalog
        var catalogReads = 0
        let pending = Task {
            await DappApprovalResolver.resolve(consent, refreshWalletCatalog: {
                catalogReads += 1
                return currentCatalog
            }, networkResolver: composition.resolveApprovalNetwork,
                customDefinitionResult: composition.compareCustomNetwork)
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false])
        currentCatalog = .init(identity: catalog.identity, orderedAccounts: [])
        gate.release.signal()
        guard case .immediate(.failure(let error)) = await pending.value else {
            return XCTFail("An account removed during network loading must not be granted")
        }
        XCTAssertEqual(error, .internalError)
        XCTAssertEqual(catalogReads, 2)
    }

    func testFinalDefinitionReadDiscardsInvalidatedConsent() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        let definition = networkDefinition()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(definition)) as? [String: Any])
        let snapshot = try fixture.enqueue(id: 1, name: "addEthereumChain", provider: .ethereum,
                                          body: ["address": "", "chainId": "0x1", "object": object])
        guard case .approval(let intent) = await requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }).prepare(
            try XCTUnwrap(snapshot.requestBinding), catalog: nil
        ) else { return XCTFail("Expected chain addition") }
        let consent = try XCTUnwrap(ApprovalReview(intent: intent).acceptAddEthereumChain(approvedAt: fixture.now))
        let gate = NetworkReadGate(entered: expectation(description: "Definition comparison started"), snapshot: networkSnapshot())
        defer { gate.release.signal() }
        let snapshotValue = networkSnapshot()
        var dependencies = AuthorityComposition.Dependencies()
        dependencies.customSnapshot = { snapshotValue }
        dependencies.freshCustomSnapshot = { .loaded(snapshotValue) }
        dependencies.definitionResult = { _ in _ = gate.read(); return .matching }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
        let pending = Task {
            await DappApprovalResolver.resolve(consent, refreshWalletCatalog: {
                XCTFail("Chain addition must not read wallets")
                return nil
            }, networkResolver: composition.resolveApprovalNetwork,
                customDefinitionResult: composition.compareCustomNetwork)
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(gate.finished)
        XCTAssertEqual(gate.mainThreadReads, [false])
        consent.invalidateAuthorization()
        gate.release.signal()
        guard case .abandon = await pending.value else {
            return XCTFail("Invalidated consent must not complete after a definition read")
        }
    }

    func testAccountConsentRejectsRouteReplacedBeforeTheFirstNetworkRead() async throws {
        let (consent, catalog) = try await approvalFixture(transaction: false)
        let replacement = try XCTUnwrap(networkSnapshot(rpcURL: "https://replacement.example/rpc").entriesByChainId[1]?.resolvedNetwork)
        let result = await DappApprovalResolver.resolve(consent, refreshWalletCatalog: { catalog },
            networkResolver: { _ in .resolved(replacement) }, customDefinitionResult: { _ in .unavailable })
        guard case .immediate(.failure(let error)) = result else {
            return XCTFail("A replacement endpoint must require new consent even if both reads agree")
        }
        XCTAssertEqual(error.code, 4100)
    }

    func testAccountSelectionBindsTheRouteForExplicitAndSuggestedNetworks() throws {
        let account = accountDescriptor()
        let selected = try XCTUnwrap(networkSnapshot().entriesByChainId[1]?.resolvedNetwork.network)
        let equivalent = try XCTUnwrap(networkSnapshot(rpcURL: "https://CUSTOM.example:443/rpc", name: "New label")
            .entriesByChainId[1]?.resolvedNetwork.network)
        var differentScale = networkDefinition()
        differentScale.nativeCurrency.decimals = 6
        let scaled = try XCTUnwrap(CustomNetworkSnapshot(records: [differentScale]).entriesByChainId[1]?.resolvedNetwork.network)
        let replacement = try XCTUnwrap(networkSnapshot(rpcURL: "https://custom.example/other").entriesByChainId[1]?.resolvedNetwork.network)
        for explicit in [true, false] {
            let action = SelectAccountAction(coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [],
                network: explicit ? replacement : selected)
            let decision = DappApprovalDecision.AccountSelection(accounts: [account], ethereumNetwork: explicit ? selected : nil)
            for network in [selected, equivalent, scaled, replacement] {
                let result = DappApprovalValidator.resolveSelection(action: action, selection: decision,
                    accounts: [account.specificAccount], network: network)
                XCTAssertEqual(result?.network, network == selected || network == equivalent ? network : nil)
            }
        }
    }

    func testFinalNetworkReadRejectsRemovalOrReplacementDuringSecondCatalogRead() async throws {
        for transaction in [false, true] {
            let cases: [(CustomNetworkSnapshot, ProviderResponseError)] = [
                (.empty, .internalError),
                (networkSnapshot(rpcURL: "https://replacement.example/rpc"), .init(messageKey: .providerNotReady, code: 4100))
            ]
            for (replacement, expectedError) in cases {
                let resolution = try await resolveAfterSecondCatalogRead(transaction: transaction, replacement: .loaded(replacement))
                guard case .immediate(.failure(let error)) = resolution else {
                    return XCTFail("A removed or replaced route must complete with a provider error; transaction=\(transaction)")
                }
                XCTAssertEqual(error, expectedError)
            }
        }
    }

    func testFinalNetworkReadRejectsUnavailableCatalogOwnedNetwork() async throws {
        let network = try XCTUnwrap(networkSnapshot().entriesByChainId[1]?.resolvedNetwork)
        for transaction in [false, true] {
            let (consent, catalog) = try await approvalFixture(transaction: transaction)
            var networkReads = 0
            let resolution = await DappApprovalResolver.resolve(consent, refreshWalletCatalog: { catalog },
                networkResolver: { _ in
                    networkReads += 1
                    return networkReads == 1 ? .resolved(network) : .catalogOwnedButUnavailable
                }, customDefinitionResult: { _ in .unavailable })
            guard case .immediate(.failure(let error)) = resolution else {
                return XCTFail("An unavailable catalog-owned route must complete with a provider error; transaction=\(transaction)")
            }
            XCTAssertEqual(error, .internalError)
            XCTAssertEqual(networkReads, 2)
        }
    }

    func testFinalNetworkReadDistinguishesRepairFromTemporaryUnavailability() async throws {
        for transaction in [false, true] {
            let corrupt = try await resolveAfterSecondCatalogRead(
                transaction: transaction, replacement: .corrupt(recovered: .empty)
            )
            guard case .immediate(.failure(let error)) = corrupt else {
                return XCTFail("A corrupt final route must explain that custom networks need repair")
            }
            XCTAssertEqual(error.message, .localized(.customNetworkRepairRequired))
            XCTAssertEqual(error.code, ProviderResponseError.internalErrorCode)

            let unavailable = try await resolveAfterSecondCatalogRead(transaction: transaction, replacement: .unavailable)
            guard case .reviewRequired = unavailable else {
                return XCTFail("Temporary storage unavailability must remain retryable")
            }
        }
    }

    func testFinalNetworkReadUsesFreshMetadataWhenRouteIsUnchanged() async throws {
        let replacement = networkSnapshot(name: "Updated Custom Ethereum")
        let expected = try XCTUnwrap(replacement.entriesByChainId[1]?.resolvedNetwork)
        for transaction in [false, true] {
            let resolution = try await resolveAfterSecondCatalogRead(transaction: transaction, replacement: .loaded(replacement))
            guard case .approved(let approval) = resolution else {
                return XCTFail("An unchanged route must remain approvable; transaction=\(transaction)")
            }
            switch approval.kind {
            case .accountSelection(_, let selection) where !transaction:
                XCTAssertEqual(selection.network, expected.network)
            case .signing(_, .ethereumTransaction(_, let network)) where transaction:
                XCTAssertEqual(network, expected)
            default:
                XCTFail("Expected the requested approval kind")
            }
        }
    }

    func testFinalNetworkReadDiscardsCancelledStaleOrInvalidatedConsent() async throws {
        for invalidation in FinalReadInvalidation.allCases {
            let (consent, catalog) = try await approvalFixture(transaction: true)
            let gate = NetworkReadGate(entered: expectation(description: "Final route recheck suspended"),
                                       snapshot: networkSnapshot(), blockingCall: 2)
            defer { gate.release.signal() }
            let composition = composition(gate: gate)
            var current = true
            var catalogReads = 0
            let pending = Task {
                await DappApprovalResolver.resolve(consent, refreshWalletCatalog: {
                    catalogReads += 1
                    return catalog
                }, networkResolver: composition.resolveApprovalNetwork,
                    customDefinitionResult: composition.compareCustomNetwork, isCurrent: { current })
            }
            await fulfillment(of: [gate.entered], timeout: 2)
            XCTAssertEqual(catalogReads, 2)
            XCTAssertEqual(gate.mainThreadReads, [false, false])
            switch invalidation {
            case .cancelled: pending.cancel()
            case .stale: current = false
            case .consumed: consent.invalidateAuthorization()
            }
            gate.release.signal()
            guard case .abandon = await pending.value else {
                return XCTFail("A final route read must discard invalidated work: \(invalidation)")
            }
        }
    }

    private enum FinalReadInvalidation: CaseIterable {
        case cancelled, stale, consumed
    }

    private func resolveAfterSecondCatalogRead(
        transaction: Bool,
        replacement: CustomNetworkSnapshotLoadResult
    ) async throws -> DurableApprovalExecutor.Resolution {
        let (consent, catalog) = try await approvalFixture(transaction: transaction)
        let snapshots = Mutex(CustomNetworkSnapshotLoadResult.loaded(networkSnapshot()))
        var dependencies = AuthorityComposition.Dependencies()
        dependencies.customSnapshot = { .empty }
        dependencies.freshCustomSnapshot = { snapshots.withLock { $0 } }
        let composition = AuthorityComposition(configuration: configuration(), dependencies: dependencies)
        let entered = expectation(description: "Second wallet catalog read suspended")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        var catalogReads = 0
        var networkReads = [Int]()
        let pending = Task {
            await DappApprovalResolver.resolve(consent, refreshWalletCatalog: {
                catalogReads += 1
                if catalogReads == 2 {
                    entered.fulfill()
                    await release.wait()
                }
                return catalog
            }, networkResolver: { chainID in
                networkReads.append(chainID)
                return await composition.resolveApprovalNetwork(chainID)
            }, customDefinitionResult: composition.compareCustomNetwork)
        }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(networkReads, [1])
        snapshots.withLock { $0 = replacement }
        release.resolve(())
        let resolution = await pending.value
        XCTAssertEqual(catalogReads, 2)
        XCTAssertEqual(networkReads, [1, 1])
        return resolution
    }

    private func approvalFixture(transaction: Bool) async throws -> (ReviewConsent, WalletReviewCatalog) {
        let account = accountDescriptor()
        let binding: ExtensionBridge.RequestBinding
        let catalog: WalletReviewCatalog
        if transaction {
            (binding, catalog) = try transactionFixture()
        } else {
            let fixture = try ApprovedExecutionTestFixture()
            let snapshot = try fixture.enqueue(id: 1, name: "requestAccounts", provider: .ethereum, body: ["address": ""])
            binding = try XCTUnwrap(snapshot.requestBinding)
            catalog = .init(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        }
        let network = try XCTUnwrap(networkSnapshot().entriesByChainId[1]?.resolvedNetwork)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(network) })
        guard case .approval(let intent) = await processor.prepare(binding, catalog: catalog) else {
            throw CocoaError(.coderInvalidValue)
        }
        let review = ApprovalReview(intent: intent)
        if case .approveTransaction(let action) = intent.action {
            var prepared = action.transaction
            prepared.nonce = "0x0"
            prepared.gas = "0x5208"
            prepared.currentBaseFeePerGas = 1
            prepared.replacePreparedFee(.legacy(gasPrice: 2), provenance: .init(gasPrice: .dapp))
            let execution = try XCTUnwrap(DappApprovalDecision.TransactionExecution(
                prepared, reviewedNetwork: network, approvedAccount: account
            ))
            return (try XCTUnwrap(review.acceptTransaction(execution: execution, approvedAt: Date())), catalog)
        }
        return (try XCTUnwrap(review.acceptAccounts(
            selection: .init(accounts: [account], ethereumNetwork: network.network), approvedAt: Date()
        )), catalog)
    }

    private func transactionFixture(in existingFixture: ApprovedExecutionTestFixture? = nil) throws -> (ExtensionBridge.RequestBinding, WalletReviewCatalog) {
        let fixture = try existingFixture ?? ApprovedExecutionTestFixture()
        let account = accountDescriptor()
        try fixture.establishGrant(account)
        let snapshot = try fixture.enqueue(id: 1, name: "signTransaction", provider: .ethereum,
                                          body: ["address": account.normalizedAddress, "chainId": "0x1",
                                                 "object": ["from": account.normalizedAddress, "to": account.normalizedAddress,
                                                            "value": "0x0", "data": "0x"]])
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()),
                                          orderedAccounts: [account.specificAccount])
        return (try XCTUnwrap(snapshot.requestBinding), catalog)
    }

    private func accountDescriptor() -> WalletAccountDescriptor {
        .init(walletID: "wallet", coin: .ethereum,
              normalizedAddress: WalletCoreProxyTestVectors.ethereumSignerAddress.lowercased(),
              derivationPath: "m/44'/60'/0'/0/0")
    }

    private func composition(gate: NetworkReadGate) -> AuthorityComposition {
        var dependencies = AuthorityComposition.Dependencies()
        dependencies.customSnapshot = { .empty }
        dependencies.freshCustomSnapshot = gate.read
        return AuthorityComposition(configuration: configuration(), dependencies: dependencies)
    }

    private func cacheDependencies(_ cache: CustomNetworkCache) -> AuthorityComposition.Dependencies {
        var dependencies = AuthorityComposition.Dependencies()
        dependencies.customSnapshot = cache.snapshot
        dependencies.routingCustomSnapshot = cache.routingSnapshot
        dependencies.freshCustomSnapshot = cache.refreshSnapshot
        dependencies.freshCustomSnapshotAsync = { await cache.refreshSnapshotWhenAvailable() }
        return dependencies
    }

    private func configuration() -> AuthorityRuntimeConfiguration {
        .init(catalog: nil, catalogOwnedChainIds: [], storage: .init(containerURL: nil), messages: .testingEnglish)
    }

    private func networkSnapshot(rpcURL: String = "https://custom.example/rpc", name: String = "Custom Ethereum") -> CustomNetworkSnapshot {
        .init(records: [networkDefinition(rpcURL: rpcURL, name: name)])
    }

    private func networkDefinition(rpcURL: String = "https://custom.example/rpc", name: String = "Custom Ethereum") -> EthereumNetworkFromDapp {
        .init(chainId: "0x1", rpcUrls: [rpcURL], blockExplorerUrls: [],
              nativeCurrency: .init(decimals: 18, name: "Ether", symbol: "ETH"), chainName: name)
    }
}

private final class NetworkReadGate: Sendable {
    private struct State {
        var snapshot: CustomNetworkSnapshot
        var mainThreadReads = [Bool]()
        var finished = false
    }

    let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    private let blockingCall: Int
    private let state: Mutex<State>

    init(entered: XCTestExpectation, snapshot: CustomNetworkSnapshot, blockingCall: Int = 1) {
        self.entered = entered
        self.blockingCall = blockingCall
        state = Mutex(State(snapshot: snapshot))
    }

    var finished: Bool { state.withLock { $0.finished } }
    var mainThreadReads: [Bool] { state.withLock { $0.mainThreadReads } }

    func replaceSnapshot(_ snapshot: CustomNetworkSnapshot) { state.withLock { $0.snapshot = snapshot } }

    func read() -> CustomNetworkSnapshotLoadResult {
        let call = state.withLock {
            $0.mainThreadReads.append(Thread.isMainThread)
            return $0.mainThreadReads.count
        }
        if call == blockingCall {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            state.withLock { $0.finished = true }
        }
        return state.withLock { .loaded($0.snapshot) }
    }
}

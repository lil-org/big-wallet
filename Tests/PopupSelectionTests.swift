import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import Synchronization
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupSelectionTests: XCTestCase, PopupTestSupport {
    func testCachedSelectionNetworkReadKeepsMainActorResponsiveAndDiscardsRejectedReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 732, provider: .ethereum), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let networks = CustomNetworkSnapshot(records: [popupTestNetwork()])
        let entered = expectation(description: "Cached selection network read started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let observations = Mutex((block: false, finished: false, mainThreadReads: [Bool]()))
        var dependencies = AuthorityComposition.Dependencies()
        dependencies.routingCustomSnapshot = { networks }
        dependencies.customSnapshot = {
            let shouldBlock = observations.withLock {
                $0.mainThreadReads.append(Thread.isMainThread)
                defer { $0.block = false }
                return $0.block
            }
            if shouldBlock {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
                observations.withLock { $0.finished = true }
            }
            return networks
        }
        let composition = AuthorityComposition(configuration: .init(
            catalog: nil, catalogOwnedChainIds: [], storage: .init(containerURL: nil), messages: .testingEnglish
        ), dependencies: dependencies)
        let controller = makePopupSessionsForTesting(
            store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false, loadNetworkCatalog: composition.loadPopupNetworkCatalog,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: requestProcessorForTesting())
        )
        _ = try await materializeToken(controller: controller, snapshot: snapshot)
        observations.withLock { $0.block = true }
        let request = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                       requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertFalse(observations.withLock { $0.finished })
        XCTAssertTrue(observations.withLock { $0.mainThreadReads.allSatisfy { !$0 } })
        let rejected = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(rejected["state"] as? String, "missing")
        release.signal()
        let late = await pending.value
        XCTAssertEqual(late["status"] as? String, "ok")
        XCTAssertEqual(late["state"] as? String, "missing")
        XCTAssertNil(late["review"])
        XCTAssertNil(late["error"])
        let events = await store.events()
        XCTAssertEqual(events, ["reject"])
    }

    func testSelectionNetworkReadReturnsWorkingAfterAnotherClientClaimsRequest() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 734, provider: .ethereum), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let networks = PopupNetworkCatalog(networks: [popupTransactionNetwork()], customNetworkIDs: [])
        let entered = expectation(description: "Selection network read suspended")
        let release = TestGate<PopupNetworkCatalog?>()
        defer { release.resolve(nil) }
        var suspendNetworkRead = false
        var networkReads = 0
        let controller = makePopupSessionsForTesting(
            store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false, loadNetworkCatalog: {
                networkReads += 1
                if suspendNetworkRead {
                    suspendNetworkRead = false
                    entered.fulfill()
                    return await release.wait()
                }
                return networks
            },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: requestProcessorForTesting())
        )
        _ = try await materializeToken(controller: controller, snapshot: snapshot)
        suspendNetworkRead = true
        let request = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                       requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        try await store.holdForeignClaim(handle: snapshot.handle)
        release.resolve(networks)
        let late = await pending.value
        XCTAssertEqual(late["status"] as? String, "ok")
        XCTAssertEqual(late["state"] as? String, "working")
        XCTAssertNil(late["review"])
        XCTAssertNil(late["error"])
        XCTAssertEqual(networkReads, 2)
    }

    func testSelectionNetworkReadRebuildsChangedCatalogWithBoundedReloads() async throws {
        for keepsChanging in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 735, provider: .ethereum), in: store)
            var catalog = WalletReviewCatalog(account: popupTestAccount())
            let networks = PopupNetworkCatalog(networks: [popupTransactionNetwork()], customNetworkIDs: [])
            let entered = expectation(description: "Selection network read suspended")
            let release = TestGate<PopupNetworkCatalog?>()
            defer { release.resolve(nil) }
            var suspendNetworkRead = false
            let changeCatalogOnRead = LockedTestValue(false)
            var networkReads = 0
            let controller = makePopupSessionsForTesting(
                store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false, loadNetworkCatalog: {
                    networkReads += 1
                    if suspendNetworkRead {
                        suspendNetworkRead = false
                        entered.fulfill()
                        return await release.wait()
                    }
                    if changeCatalogOnRead.value { catalog = WalletReviewCatalog(account: popupTestAccount()) }
                    return networks
                },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: requestProcessorForTesting())
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            suspendNetworkRead = true
            let request = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                           requestToken: snapshot.handle.requestToken)
            let pending = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            catalog = WalletReviewCatalog(account: popupTestAccount())
            changeCatalogOnRead.value = keepsChanging
            release.resolve(networks)
            let late = await pending.value
            XCTAssertEqual(late["status"] as? String, "ok")
            XCTAssertEqual(late["state"] as? String, keepsChanging ? "working" : "review")
            XCTAssertNil(late["error"])
            XCTAssertEqual(networkReads, 3)
            if !keepsChanging {
                let review = try XCTUnwrap(late["review"] as? [String: Any])
                XCTAssertNotEqual(review["reviewToken"] as? String, token)
            }
            let events = await store.events()
            XCTAssertTrue(events.isEmpty)
        }
    }

    func testSelectionNetworkReadPreservesUnavailabilityAndCancellation() async throws {
        for cancelled in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 736, provider: .ethereum), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let networks = PopupNetworkCatalog(networks: [popupTransactionNetwork()], customNetworkIDs: [])
            let entered = expectation(description: "Selection network read suspended")
            let release = TestGate<PopupNetworkCatalog?>()
            defer { release.resolve(nil) }
            var suspendNetworkRead = false
            var networkReads = 0
            let controller = makePopupSessionsForTesting(
                store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false, loadNetworkCatalog: {
                    networkReads += 1
                    if suspendNetworkRead {
                        suspendNetworkRead = false
                        entered.fulfill()
                        return await release.wait()
                    }
                    return networks
                },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: requestProcessorForTesting())
            )
            _ = try await materializeToken(controller: controller, snapshot: snapshot)
            suspendNetworkRead = true
            let request = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                           requestToken: snapshot.handle.requestToken)
            let pending = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            if cancelled { pending.cancel() }
            release.resolve(cancelled ? networks : nil)
            let late = await pending.value
            XCTAssertEqual(late["status"] as? String, "unavailable")
            XCTAssertNil(late["state"])
            XCTAssertNil(late["review"])
            XCTAssertEqual(networkReads, 2)
        }
    }

    func testSelectionNetworkLookupCannotApproveAfterRejectionOrCompetingApproval() async throws {
        for rejects in [true, false] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 733, provider: .ethereum), in: store)
            let account = popupTestAccount()
            let catalog = WalletReviewCatalog(account: account)
            let network = popupTransactionNetwork()
            let entered = expectation(description: "Selection network lookup suspended")
            let release = TestGate<ApprovalNetworkResolution>()
            defer { release.resolve(.unavailable) }
            var lookups = 0
            var executions = 0
            let controller = makePopupSessionsForTesting(
                store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false,
                loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
                approvalNetworkResolver: { _ in
                    lookups += 1
                    if lookups == 1 {
                        entered.fulfill()
                        return await release.wait()
                    }
                    return .resolved(.init(network: network, source: .custom))
                },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, _, permit in
                    executions += 1
                    return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
                }) { _, _ in
                    .approval(.selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                        initiallyConnectedProviders: [], network: network)))
                })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approval = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: ["selectedAccounts": [0], "chainId": network.chainIdHexString])
            let pending = Task { await controller.dispatchJSON(request: approval, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            if rejects {
                _ = await controller.dispatchJSON(request: try popupCommand(subject: "rejectRequest", id: snapshot.handle.id,
                    requestToken: snapshot.handle.requestToken), profileIdentifier: nil)
            } else {
                _ = await controller.dispatchJSON(request: approval, profileIdentifier: nil)
            }
            release.resolve(.resolved(.init(network: network, source: .custom)))
            let late = await pending.value
            XCTAssertNil(late["review"])
            XCTAssertEqual(executions, rejects ? 0 : 1)
            let events = await store.events()
            XCTAssertEqual(events.filter { $0 == "claim" }.count, rejects ? 0 : 1)
        }
    }

    func testFinalSelectionDistinguishesRemovedAndUnavailableAccountsAfterClaim() async throws {
#if os(macOS)
        let modes = [false, true]
#else
        let modes = [false]
#endif
        for (native, knownButUnavailable) in modes.flatMap({ mode in [false, true].map { (mode, $0) } }) {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 601, provider: .ethereum,
                revisions: popupRevisions(ethereum: 1, solana: 0)
            ), in: store)
            let account = popupTestAccount()
            var access = WalletReviewCatalog(account: account)
            let network = popupTransactionNetwork()
            var executions = 0
            let processor = CompactPopupAccessProcessor(execute: { request, _, _, permit in
                executions += 1
                return approvedFailureForTesting(.internalError, permit: permit)
            }) { _, _ in
                .approval(.selectAccount(.init(
                    coinType: .ethereum, selectedAccounts: [],
                    initiallyConnectedProviders: [], network: network
                )))
            }
            await store.observeNextClaim { _ in
                access = WalletReviewCatalog(
                    identity: access.identity, orderedAccounts: [],
                    knownAccounts: knownButUnavailable ? access.knownAccounts : []
                )
            }

            if native {
#if os(macOS)
                let decision = DappApprovalDecision.accountSelection(.init(
                    accounts: [.init(walletID: "wallet", account: account)],
                    ethereumNetwork: network
                ))
                let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: decision)
                let finalizer = makePopupNativeFinalizerForTesting(
                    store: store,
                    executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                    ),
                    refreshWalletCatalog: { access },
                    networkResolver: { _ in
                        .resolved(ResolvedEthereumNetwork(network: network, source: .custom))
                    }
                )
                let result = await finalizer.attempt(consent: authorization)
                let error = await store.completedErrorCode(handle: snapshot.handle)
                let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
                XCTAssertEqual(result, knownButUnavailable ? .reviewRequired : .responseReady)
                XCTAssertEqual(error, knownButUnavailable ? nil : ProviderResponseError.internalErrorCode)
                XCTAssertFalse(committed)
                let events = await store.events()
                XCTAssertEqual(events, ["nativeClaim", knownButUnavailable ? "returnToReview" : "complete"])
#endif
            } else {
                let controller = makePopupSessionsForTesting(
                    store: store,
                    walletEnvironment: popupWalletEnvironment(reviewCatalog: { access }),
                    loadsTransactionContext: false,
                    loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
                    approvalNetworkResolver: { _ in .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) },
                    executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                    )
                )
                let token = try await materializeToken(controller: controller, snapshot: snapshot)
                let command = try popupCommand(
                    subject: "approveRequest", id: snapshot.handle.id,
                    requestToken: snapshot.handle.requestToken, reviewToken: token,
                    payload: [
                        "selectedAccounts": [0],
                        "chainId": network.chainIdHexString,

                    ]
                )
                let response = await controller.dispatchJSON(request: command, profileIdentifier: nil)
                let error = await store.completedErrorCode(handle: snapshot.handle)
                let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
                let events = await store.events()
                XCTAssertEqual(response["status"] as? String, "ok")
                XCTAssertEqual(error, knownButUnavailable ? nil : ProviderResponseError.internalErrorCode)
                XCTAssertFalse(committed)
                XCTAssertEqual(events, ["claim", knownButUnavailable ? "returnToReview" : "complete"])
                if knownButUnavailable {
                    XCTAssertEqual(response["state"] as? String, "error")
                    XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"])
                } else {
                    let retried = try await retryApproval(controller: controller, snapshot: snapshot)
                    XCTAssertEqual(retried["state"] as? String, "missing")
                }

            }
            XCTAssertEqual(executions, 0)
        }
    }

    func testSelectionCatalogRemovalRequiresSecureSetup() async throws {
        var refreshEvents = [String]()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let catalogAvailable = LockedTestValue(true)
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 21), in: store)
        let processor = CompactPopupProcessor { request in
            .approval(.switchAccount(SelectAccountAction(
                coinType: nil,
                selectedAccounts: [],
                initiallyConnectedProviders: [.ethereum],
                network: nil
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: {
                    refreshEvents.append("catalog")
                    return catalogAvailable.value ? catalog : nil
                }
            ),
            loadsTransactionContext: false,
            invalidateNetworkCache: { refreshEvents.append("invalidate") },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: 21,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        refreshEvents.removeAll()
        catalogAvailable.value = false
        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(Set(response.json.keys), ["id", "state", "actions", "error", "status"])
        XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"])
        XCTAssertEqual(response["error"] as? String, Strings.secureApprovalSetupRequired)
        XCTAssertEqual(response["state"] as? String, "error")
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
        XCTAssertEqual(refreshEvents, ["catalog"])
    }

    func testAccountSelectionRejectsInvalidEntriesWithoutClaimingOrDroppingAccounts() async throws {
        let firstAccount = WalletAccount(
            address: WalletCoreProxyTestVectors.sequentialSolanaAddress,
            coin: .solana,
            derivation: .solanaSolana,
            derivationPath: "m/44'/501'/0'/0'",
            publicKey: "",
            extendedPublicKey: ""
        )
        let secondAccount = WalletAccount(
            address: WalletCoreProxyTestVectors.oneSolanaAddress,
            coin: .solana,
            derivation: .solanaSolana,
            derivationPath: "m/44'/501'/1'/0'",
            publicKey: "",
            extendedPublicKey: ""
        )
        let wrongCoinAccount = popupTestAccount()
        let catalog = WalletReviewCatalog(accounts: [firstAccount, secondAccount, wrongCoinAccount].map {
            SpecificWalletAccount(walletId: "wallet", account: $0)
        })

        let selections = [[0, 0], [0, 1], [2], [3], [0, 3], [16_383]]
        for invalid in [[-1], [16_384], [0, 1, 2]] {
            XCTAssertThrowsError(try popupCommand(
                subject: "approveRequest", id: 40,
                requestToken: "00000000-0000-4000-8000-000000000040",
                reviewToken: "00000000-0000-4000-8000-000000000041",
                payload: ["selectedAccounts": invalid]
            ))
        }

        for (index, selectedAccounts) in selections.enumerated() {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 40 + index, provider: .solana), in: store)
            var resolveCount = 0
            let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
                resolveCount += 1
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { request in
                .approval(.selectAccount(SelectAccountAction(
                    coinType: .solana,
                    selectedAccounts: [],
                    initiallyConnectedProviders: [],
                    network: nil
                )))
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(
                    reviewCatalog: { catalog }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                )
            )
            let token = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )
            let approve = try popupCommand(
                subject: "approveRequest",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken,
                reviewToken: token,
                payload: [
                    "selectedAccounts": selectedAccounts,
                ]
            )

            let response = await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
            let events = await store.events()

            XCTAssertEqual(response["status"] as? String, "ok")
            XCTAssertEqual(resolveCount, 0)
            XCTAssertTrue(events.isEmpty)
            let stateRequest = try popupCommand(
                subject: "getApprovalState",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let state = await controller.dispatchJSON(
                request: stateRequest,
                profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "review")
            XCTAssertEqual(state["error"] as? String, Strings.somethingWentWrong)
            XCTAssertEqual((state["review"] as? [String: Any])?["reviewToken"] as? String, token)
        }
    }

    func testAccountSelectionRejectsAReorderedIndexBeforeClaiming() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 47, provider: .solana), in: store)
        let first = SpecificWalletAccount(walletId: "first", account: popupSolanaTestAccount())
        let second = SpecificWalletAccount(walletId: "second", account: popupSolanaTestAccount())
        var catalog = WalletReviewCatalog(accounts: [first, second])
        let processor = CompactPopupProcessor { _ in
            .approval(.selectAccount(SelectAccountAction(
                coinType: .solana, selectedAccounts: [], initiallyConnectedProviders: [], network: nil
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false, executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        catalog = WalletReviewCatalog(accounts: [second, first], identity: catalog.identity)
        let command = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken,
            reviewToken: token, payload: ["selectedAccounts": [0]]
        )

        let response = await controller.dispatchJSON(request: command, profileIdentifier: nil)
        let events = await store.events()
        let review = try XCTUnwrap(response["review"] as? [String: Any])
        XCTAssertEqual(response["status"] as? String, "ignored")
        XCTAssertNotEqual(try XCTUnwrap(review["reviewToken"] as? String), token)
        XCTAssertTrue(events.isEmpty)
    }

    func testAccountSelectionResolvesTheReviewedIndexAndNetworkThroughExecution() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 43, provider: .ethereum), in: store)
        let account = WalletAccount(
            address: "0xabcdefabcdefabcdefabcdefabcdefabcdefabcd",
            coin: .ethereum,
            derivation: .default,
            derivationPath: popupTestAccount().derivationPath,
            publicKey: "",
            extendedPublicKey: ""
        )
        let selected = SpecificWalletAccount(walletId: "wallet", account: account)
        let catalog = WalletReviewCatalog(accounts: [
            SpecificWalletAccount(walletId: "sibling", account: account), selected,
        ])
        let network = popupTransactionNetwork()
        var executionCount = 0
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            executionCount += 1
            guard case .accountSelection(_, let selection) = approval.kind else {
                XCTFail("Expected account selection")
                return .rollback
            }
            XCTAssertEqual(selection.accounts, [selected])
            XCTAssertEqual(selection.network, network)
            return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
        }) { _, _ in
            .approval(.selectAccount(SelectAccountAction(
                coinType: .ethereum,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: network
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false,
            loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
            approvalNetworkResolver: { $0 == network.chainId ? .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) : .missing },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [
                "selectedAccounts": [1],
                "chainId": network.chainIdHexString,
            ]
        )

        let response = await controller.dispatchJSON(request: command, profileIdentifier: nil)
        let completed = await store.response(handle: snapshot.handle)

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(executionCount, 1)
        XCTAssertEqual(completed?["result"] as? [String], [account.address])
    }

    func testSelectionDraftPreservesPreparedActionAndReviewRevision() throws {
        let account = SpecificWalletAccount(walletId: "wallet", account: popupTestAccount())
        let network = popupTransactionNetwork()
        for switchesAccount in [false, true] {
            let fixture = try ApprovedExecutionTestFixture()
            if switchesAccount {
                try fixture.establishGrant(popupTestAccountDescriptor())
                try fixture.establishGrant(WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount()))
            }
            let snapshot = try fixture.enqueue(
                id: 1, name: switchesAccount ? "switchAccount" : "requestAccounts",
                provider: switchesAccount ? .unknown : .ethereum,
                body: switchesAccount ? [:] : ["address": "", "chainId": "0x1"]
            )
            let action = SelectAccountAction(
                coinType: switchesAccount ? nil : .ethereum,
                selectedAccounts: [],
                initiallyConnectedProviders: switchesAccount ? [.ethereum, .solana] : [],
                network: nil
            )
            let session = PopupRequestSession(intent: try reviewIntentForTesting(
                binding: XCTUnwrap(snapshot.requestBinding),
                action: switchesAccount ? .switchAccount(action) : .selectAccount(action)
            ), reviewCatalog: WalletReviewCatalog(account: account.account),
                transactionApprovalOperations: unusedPopupTransactionOperations())
            let token = session.reviewToken
            let revision = session.presentationRevision
            XCTAssertTrue(session.setSelection(accounts: [account], network: network))

            let prepared: SelectAccountAction
            switch session.preparedAction {
            case .selectAccount(let original), .switchAccount(let original):
                prepared = original
            default:
                return XCTFail("Selection draft changed the action kind")
            }
            XCTAssertTrue(prepared.selectedAccounts.isEmpty)
            XCTAssertEqual(prepared.network, AuthorityTestNetworks.ethereum)
            let reviewed = try XCTUnwrap(session.selectionDraft)
            XCTAssertEqual(reviewed.selectedAccounts, [account])
            XCTAssertEqual(reviewed.network, network)
            XCTAssertEqual(session.reviewToken, token)
            XCTAssertEqual(session.presentationRevision, revision)
            guard case .review(let presentation) = session.publicPresentation else {
                return XCTFail("Expected selection presentation")
            }
            let presented: SelectAccountAction
            let presentedDraft: PopupReviewSnapshot.Selection
            switch presentation.content {
            case .selectAccount(let action, let draft):
                XCTAssertFalse(switchesAccount)
                presented = action
                presentedDraft = draft
            case .switchAccount(let action, let draft):
                XCTAssertTrue(switchesAccount)
                presented = action
                presentedDraft = draft
            default:
                return XCTFail("Selection presentation changed the action kind")
            }
            XCTAssertEqual(presented.selectedAccounts, prepared.selectedAccounts)
            XCTAssertEqual(presented.network, prepared.network)
            XCTAssertEqual(presented.coinType, prepared.coinType)
            XCTAssertEqual(presented.initiallyConnectedProviders, prepared.initiallyConnectedProviders)
            XCTAssertEqual(presentedDraft.selectedAccounts, reviewed.selectedAccounts)
            XCTAssertEqual(presentedDraft.network, reviewed.network)
            XCTAssertEqual(presentation.reviewToken, token)
            let renderedPresentation = PopupReviewSnapshot(reviewToken: presentation.reviewToken,
                content: presentation.content, reviewCatalog: presentation.reviewCatalog, feedback: presentation.feedback,
                networkCatalog: .init(networks: [network], customNetworkIDs: [network.chainId]))
            let state = PopupApprovalStatePresenter(environment: popupPresentationEnvironment(), messages: ApplicationServices.shared.messages).state(
                id: session.handle.id, presentation: .review(renderedPresentation))
            guard case .review(let rendered, _, _) = state.content,
                  case .accountSelection(let selection) = rendered.content else {
                return XCTFail("Expected rendered selection")
            }
            XCTAssertEqual(selection.selectedAccounts.map(\.address), [account.account.address])
            XCTAssertEqual(selection.networks?.filter(\.isSelected).map(\.chainId), [network.chainIdHexString])
            XCTAssertTrue(selection.canSelectNetwork)
            XCTAssertEqual(selection.allowsEmptySelection, switchesAccount)
            let claimToken = try XCTUnwrap(session.beginApproval())
            XCTAssertTrue(session.acceptClaim(token: claimToken))
            let consent = try XCTUnwrap(session.acceptAccounts(.init(
                accounts: [WalletAccountDescriptor(walletID: account.walletId, account: account.account)],
                ethereumNetwork: nil
            ), approvedAt: Date()))
            guard case .accountSelection(let decision) = consent.decision else {
                return XCTFail("Expected account-selection consent")
            }
            XCTAssertNil(decision.ethereumNetwork)
        }
    }

    func testSelectionCatalogFailureRebuildsReviewAndRequiresExplicitRetryNetwork() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 705, provider: .ethereum), in: store)
        let account = popupTestAccount()
        var catalog = WalletReviewCatalog(account: account)
        var failNextCatalogRead = false
        let network = popupTransactionNetwork()
        let processor = PreparationRecordingDappRequestProcessor()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if failNextCatalogRead {
                    failNextCatalogRead = false
                    return nil
                }
                return catalog
            }),
            loadsTransactionContext: false,
            loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
            approvalNetworkResolver: { $0 == network.chainId ? .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) : .missing },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.observeNextClaim { _ in failNextCatalogRead = true }
        let selected = 0
        let first = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: ["selectedAccounts": [selected], "chainId": network.chainIdHexString,
                      ]
        )
        let failed = await controller.dispatchJSON(request: first, profileIdentifier: nil)
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(failed["actions"] as? [String], ["retry", "reject"])
        XCTAssertNil(failed["review"])
        let retried = await controller.dispatchJSON(request: try popupCommand(
            subject: "retryApproval", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        let retriedReview = try XCTUnwrap(retried["review"] as? [String: Any])
        let retryToken = try XCTUnwrap(retriedReview["reviewToken"] as? String)
        XCTAssertEqual(retried["state"] as? String, "review")
        XCTAssertNotEqual(retryToken, token)
        XCTAssertEqual((retriedReview["selectedAccounts"] as? [[String: Any]])?.first?["accountIndex"] as? Int, selected)
        let invalid = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: retryToken,
            payload: ["selectedAccounts": [selected, selected], ]
        )
        let invalidResponse = await controller.dispatchJSON(request: invalid, profileIdentifier: nil)
        let retained = try XCTUnwrap(invalidResponse["review"] as? [String: Any])
        XCTAssertEqual(retained["reviewToken"] as? String, retryToken)
        XCTAssertEqual((retained["selectedAccounts"] as? [[String: Any]])?.first?["accountIndex"] as? Int, selected)

        let missingNetwork = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: retryToken,
            payload: ["selectedAccounts": [selected]]
        ), profileIdentifier: nil)
        XCTAssertEqual(missingNetwork["state"] as? String, "review")
        let eventsBeforeRetry = await store.events()
        XCTAssertEqual(eventsBeforeRetry, ["claim", "returnToReview"])
        let retry = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: retryToken,
            payload: ["selectedAccounts": [selected], "chainId": network.chainIdHexString]
        )
        _ = await controller.dispatchJSON(request: retry, profileIdentifier: nil)
        guard case .snapshot(let grant) = await store.bridge.configurationSnapshot(
            configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
        ) else { return XCTFail("Expected the approved account and network") }
        XCTAssertEqual(grant.ethereumAccount, popupTestAccountDescriptor())
        XCTAssertEqual(grant.ethereumChainId, network.chainIdHexString)
        XCTAssertEqual(processor.preparations, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "returnToReview", "claim", "complete"])

        let next = try await enqueue(popupSnapshot(id: 706, provider: .unknown), in: store)
        let nextToken = try await materializeToken(controller: controller, snapshot: next)
        await store.observeNextClaim { _ in failNextCatalogRead = true }
        let nextApproval = try popupCommand(
            subject: "approveRequest", id: next.handle.id,
            requestToken: next.handle.requestToken, reviewToken: nextToken,
            payload: ["selectedAccounts": [selected], "chainId": network.chainIdHexString,
                      ]
        )
        let nextFailed = await controller.dispatchJSON(request: nextApproval, profileIdentifier: nil)
        XCTAssertEqual(nextFailed["state"] as? String, "error")
        XCTAssertEqual(nextFailed["actions"] as? [String], ["retry", "reject"])
        catalog = WalletReviewCatalog(accounts: [SpecificWalletAccount(walletId: "replacement-wallet", account: account)])
        let stillFailed = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: next.handle.id,
            requestToken: next.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(stillFailed["state"] as? String, "error")
        XCTAssertEqual(stillFailed["error"] as? String, nextFailed["error"] as? String)
        let refreshed = await controller.dispatchJSON(request: try popupCommand(
            subject: "retryApproval", id: next.handle.id,
            requestToken: next.handle.requestToken
        ), profileIdentifier: nil)
        let refreshedReview = try XCTUnwrap(refreshed["review"] as? [String: Any])
        XCTAssertNotEqual(refreshedReview["reviewToken"] as? String, nextToken)
        XCTAssertEqual((refreshedReview["selectedAccounts"] as? [[String: Any]])?.isEmpty, true)
        XCTAssertEqual(processor.preparations, 4)
    }

    func testSelectionRequiresNewConsentWhenDisplayedRouteIsReplaced() async throws {
        for rereadBeforeApproval in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 710, provider: .ethereum), in: store)
            let account = popupTestAccount()
            let catalog = WalletReviewCatalog(account: account)
            let original = popupTransactionNetwork()
            let replacement = EthereumNetwork(chainId: original.chainId, name: original.name, symbol: original.symbol,
                nativeCurrencyDecimals: original.nativeCurrencyDecimals,
                rpcEndpoint: .unauthenticated(try XCTUnwrap(URL(string: "https://new.example"))),
                isTestnet: original.isTestnet, mightShowPrice: false, explorer: nil)
            var current = original
            var executions = 0
            let controller = makePopupSessionsForTesting(
                store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false,
                loadNetworkCatalog: { .init(networks: [current], customNetworkIDs: [current.chainId]) },
                approvalNetworkResolver: { _ in .resolved(.init(network: current, source: .custom)) },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, approval, _, permit in
                    executions += 1
                    guard case .accountSelection(_, let selection) = approval.kind else {
                        XCTFail("Expected an approved selection")
                        return .rollback
                    }
                    XCTAssertEqual(selection.network, replacement)
                    return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
                }) { _, _ in
                    .approval(.selectAccount(.init(coinType: .ethereum, selectedAccounts: [],
                        initiallyConnectedProviders: [], network: nil)))
                })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            current = replacement
            if rereadBeforeApproval {
                let newToken = try await materializeToken(controller: controller, snapshot: snapshot)
                XCTAssertNotEqual(newToken, token)
            }
            let payload: [String: Any] = [
                "selectedAccounts": [0],
                "chainId": original.chainIdHexString,
            ]
            let stale = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken,
                reviewToken: token, payload: payload), profileIdentifier: nil)
            XCTAssertEqual(stale["status"] as? String, "ignored")
            XCTAssertEqual(executions, 0)
            let events = await store.events()
            XCTAssertTrue(events.isEmpty)
            let fresh = try XCTUnwrap((stale["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(fresh, token)
            _ = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken,
                reviewToken: fresh, payload: payload), profileIdentifier: nil)
            XCTAssertEqual(executions, 1)
        }
    }

    func testSelectionPersistsFailureWhenNetworkDisappearsAfterClaim() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 707, provider: .ethereum), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let network = popupTransactionNetwork()
        var networkAvailable = true
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false,
            loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
            approvalNetworkResolver: { _ in networkAvailable ? .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) : .missing },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, _, permit in
                    XCTFail("Removed network must not execute")
                    return .rollback
                }) { _, _ in
                    .approval(.selectAccount(.init(
                        coinType: .ethereum, selectedAccounts: Set(catalog.orderedAccounts),
                        initiallyConnectedProviders: [], network: network
                    )))
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.observeNextClaim { _ in networkAvailable = false }
        let response = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: [
                "selectedAccounts": [0],
                "chainId": network.chainIdHexString,
            ]
        ), profileIdentifier: nil)
        XCTAssertEqual(response["status"] as? String, "ok")
        let error = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
        let events = await store.events()
        XCTAssertEqual(error, ProviderResponseError.internalErrorCode)
        XCTAssertFalse(committed)
        XCTAssertEqual(events, ["claim", "complete"])
        let retried = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(retried["state"] as? String, "missing")
    }

    func testSelectionNetworkCorruptionAfterClaimCompletesWithRepairGuidance() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 709, provider: .ethereum), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let networks = CustomNetworkSnapshot(records: [popupTestNetwork()])
        let network = try XCTUnwrap(networks.orderedEntries.first?.resolvedNetwork.network)
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
        let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false,
            loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
            approvalNetworkResolver: { resolver.approvalResolution(chainId: $0) },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, _, _ in
                XCTFail("A network requiring repair must not grant account access")
                return .rollback
            }) { _, _ in
                .approval(.selectAccount(.init(
                    coinType: .ethereum, selectedAccounts: Set(catalog.orderedAccounts),
                    initiallyConnectedProviders: [], network: network
                )))
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.observeNextClaim { _ in storage.withLock { $0 = .corrupt(recovered: .empty) } }
        let result = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: [
                "selectedAccounts": [0],
                "chainId": network.chainIdHexString,
            ]
        ), profileIdentifier: nil)
        XCTAssertEqual(result["status"] as? String, "ok")
        let response = await store.response(handle: snapshot.handle)
        let error = try XCTUnwrap(response?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        XCTAssertNil(response?["result"])
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
        let events = await store.events()
        XCTAssertFalse(committed)
        XCTAssertEqual(events, ["claim", "complete"])
        let retried = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(retried["state"] as? String, "missing")
    }

    func testSelectionResolvesNetworkLossBetweenReviewAndApproval() async throws {
        for temporarilyUnavailable in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 708, provider: .ethereum), in: store)
            let account = popupTestAccount()
            let catalog = WalletReviewCatalog(account: account)
            let network = popupTransactionNetwork()
            let available = ApprovalNetworkResolution.resolved(.init(network: network, source: .custom))
            var resolution = available
            var executions = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false,
                loadNetworkCatalog: { .init(networks: [network], customNetworkIDs: [network.chainId]) },
                approvalNetworkResolver: { _ in resolution },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, _, permit in
                        executions += 1
                        return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
                    }) { _, _ in
                        .approval(.selectAccount(.init(
                            coinType: .ethereum, selectedAccounts: Set(catalog.orderedAccounts),
                            initiallyConnectedProviders: [], network: network
                        )))
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            resolution = temporarilyUnavailable ? .unavailable : .missing
            let payload: [String: Any] = [
                "selectedAccounts": [0],
                "chainId": network.chainIdHexString,
            ]
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: payload
            )
            let first = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(executions, 0)
            let error = await store.completedErrorCode(handle: snapshot.handle)
            let events = await store.events()
            if !temporarilyUnavailable {
                XCTAssertEqual(error, ProviderResponseError.internalErrorCode)
                XCTAssertEqual(events, ["claim", "complete"])
                continue
            }

            XCTAssertNil(error)
            XCTAssertEqual(first["state"] as? String, "error")
            XCTAssertEqual(first["actions"] as? [String], ["retry", "reject"])
            XCTAssertEqual(events, ["claim", "returnToReview"])
            resolution = available
            let polled = await controller.dispatchJSON(request: try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ), profileIdentifier: nil)
            XCTAssertEqual(polled["state"] as? String, "error")
            _ = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(executions, 0)
            let reviewed = try await retryApproval(controller: controller, snapshot: snapshot)
            let freshToken = try XCTUnwrap((reviewed["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(freshToken, token)
            _ = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: freshToken, payload: payload
            ), profileIdentifier: nil)
            let finalEvents = await store.events()
            XCTAssertEqual(executions, 1)
            XCTAssertEqual(finalEvents, ["claim", "returnToReview", "claim", "complete"])
        }
    }
}

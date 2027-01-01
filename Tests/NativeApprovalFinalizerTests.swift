#if os(macOS)
import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class NativeApprovalFinalizerTests: XCTestCase, PopupTestSupport {
    func testNativeFinalizerDoesNotReprepareAcceptedIntent() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 814, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let approvedAccount = popupTestAccountDescriptor()
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .message(.init(approvedAccount: approvedAccount, solanaCluster: nil))
        )
        var catalogRefreshes = 0
        var signerCreations = 0
        var executions = 0
        let processor = CompactPopupProcessor(walletIndependent: true, execute: { _, _, _, permit in
            executions += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in
            XCTFail("Accepted immutable intent must not be prepared again")
            return .immediate(.failure(.internalError))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: {
                catalogRefreshes += 1
                return WalletReviewCatalog(account: popupTestAccount())
            },
            makeSigningPreparation: { signingAuthorization in
                signerCreations += 1
                return makeWalletSigningPreparationForTesting(
                    scope: signingAuthorization,
                    isCurrent: { true },
                    sign: { _, _ in .failure(.failedToSign) },
                    commit: .native
                )
            },
            networkResolver: { _ in
                XCTFail("Message resolution must not look up a network")
                return .missing
            }
        )

        let result = await finalizer.attempt(consent: authorization)
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(errorCode, 4001)
        XCTAssertTrue(committed)
        XCTAssertEqual(catalogRefreshes, 1)
        XCTAssertEqual(signerCreations, 1)
        XCTAssertEqual(executions, 1)
    }

    func testNativeFinalizerKeepsApprovedWalletWhenAnotherWalletHasSameAddress() async throws {
        for transactionApproval in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 812, provider: .ethereum,
                method: transactionApproval ? "signTransaction" : "signPersonalMessage"
            ), in: store)
            let approvedAccount = popupTestAccountDescriptor()
            let decision: DappApprovalDecision = transactionApproval
                ? .transaction(try await popupTransactionDecision())
                : .message(.init(approvedAccount: approvedAccount, solanaCluster: nil))
            let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: decision)
            let account = popupTestAccount()
            let replacementWalletID = "replacement-wallet"
            let catalog = WalletReviewCatalog(accounts: [
                SpecificWalletAccount(walletId: replacementWalletID, account: account),
                SpecificWalletAccount(walletId: approvedAccount.walletID, account: account),
            ])
            var signerCreations = 0
            var executions = 0
            let processor = CompactPopupProcessor(execute: { _, _, _, permit in
                executions += 1
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { _ in
                XCTFail("A matching address in another wallet must not remap the accepted intent")
                return .immediate(.failure(.internalError))
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                ),
                refreshWalletCatalog: { catalog },
                    makeSigningPreparation: { signingAuthorization in
                    XCTAssertEqual(signingAuthorization.approvedAccount, approvedAccount)
                    signerCreations += 1
                    return makeWalletSigningPreparationForTesting(
                        scope: signingAuthorization,
                        isCurrent: { true },
                        sign: { _, _ in .failure(.failedToSign) },
                        commit: .native
                    )
                },
                networkResolver: popupApprovalNetwork
            )

            let result = await finalizer.attempt(consent: authorization)
            let errorCode = await store.completedErrorCode(handle: snapshot.handle)
            let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)

            XCTAssertEqual(result, .responseReady)
            XCTAssertEqual(errorCode, 4001)
            XCTAssertTrue(committed)
            XCTAssertEqual(signerCreations, 1)
            XCTAssertEqual(executions, 1)
        }
    }

    func testNativeFinalizerAddChainDoesNotCreateOrPassSigner() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 813, provider: .ethereum, method: "addEthereumChain"
        ), in: store)
        let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: .addEthereumChain)
        var executions = 0
        let processor = CompactPopupProcessor(execute: { request, approval, signer, permit in
            executions += 1
            XCTAssertNil(signer)
            XCTAssertNil(approval.signingAccount)
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in
            .approval(.addEthereumChain(AddEthereumChainAction(chainToAdd: popupTestNetwork())))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                makeSigningPreparation: { signingAuthorization in
                XCTFail("Adding a chain must not create a signer")
                return makeWalletSigningPreparationForTesting(
                    scope: signingAuthorization,
                    isCurrent: { true },
                    sign: { _, _ in .failure(.failedToSign) },
                    commit: .native
                )
            },
            networkResolver: popupApprovalNetwork
        )

        let result = await finalizer.attempt(consent: authorization)

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(executions, 1)
    }

    func testNativeFinalizerSharesCanonicalSelectionAndDisconnectRules() async throws {
        let account = WalletAccount(
            address: "0xabcdefabcdefabcdefabcdefabcdefabcdefabcd",
            coin: .ethereum,
            derivation: .default,
            derivationPath: popupTestAccount().derivationPath,
            publicKey: "",
            extendedPublicKey: ""
        )
        let specific = SpecificWalletAccount(walletId: "wallet", account: account)
        let identity = WalletAccountDescriptor(walletID: "wallet", account: account)
        let solana = SpecificWalletAccount(walletId: "wallet", account: popupSolanaTestAccount())
        let solanaIdentity = WalletAccountDescriptor(walletID: solana.walletId, account: solana.account)
        let network = popupTransactionNetwork()
        let cases: [(name: String, accounts: [SpecificWalletAccount], selection: [WalletAccountDescriptor], selectedChainID: String?, network: EthereumNetwork?, allowed: Bool)] = [
            ("normalized identity", [specific], [identity], network.chainIdHexString, network, true),
            ("reviewed network fallback", [specific], [identity], nil, AuthorityTestNetworks.withChainIdHex(network.chainIdHexString), true),
            ("explicit network overrides review", [specific], [identity], "0x1", AuthorityTestNetworks.ethereum, true),
            ("missing explicit network does not fall back", [specific], [identity], "0x1", nil, false),
            ("ambiguous identity", [specific, specific], [identity], network.chainIdHexString, network, false),
            ("disconnect after selected network removal", [], [], network.chainIdHexString, nil, true),
            ("disconnect after reviewed network removal", [], [], nil, nil, true),
            ("Solana only after selected network removal", [solana], [solanaIdentity], network.chainIdHexString, nil, true),
            ("Solana only after reviewed network removal", [solana], [solanaIdentity], nil, nil, true),
        ]
        for (index, scenario) in cases.enumerated() {
            let store = try makeStore()
            try await store.establishGrant(
                identity, configurationKey: "https://wallet.example", profileIdentifier: nil,
                chainID: network.chainIdHexString
            )
            let snapshot = try await enqueue(popupSnapshot(id: 800 + index, provider: .unknown), in: store)
            let decision = DappApprovalDecision.accountSelection(.init(
                accounts: scenario.selection,
                ethereumNetwork: scenario.selectedChainID.flatMap { $0 == network.chainIdHexString ? network : AuthorityTestNetworks.withChainIdHex($0) }
            ))
            let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: decision)
            guard case .switchAccount(let reviewedSelection) = authorization.intent.action else {
                return XCTFail("Expected a manual account selection review")
            }
            XCTAssertEqual(reviewedSelection.network?.chainIdHexString, network.chainIdHexString, scenario.name)

            var executionCount = 0
            var catalogRefreshes = 0
            var networkLookups = 0
            let processor = CompactPopupProcessor(execute: { _, approval, _, permit in
                executionCount += 1
                guard case .accountSelection(_, let selection) = approval.kind else {
                    XCTFail("Expected the resolved account selection")
                    return .rollback
                }
                XCTAssertEqual(selection.network, scenario.network, scenario.name)
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { _ in
                .approval(.switchAccount(SelectAccountAction(
                    coinType: nil,
                    selectedAccounts: [],
                    initiallyConnectedProviders: [.ethereum],
                    network: network
                )))
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                ),
                refreshWalletCatalog: {
                    catalogRefreshes += 1
                    return WalletReviewCatalog(accounts: scenario.accounts)
                },
                networkResolver: { chainID in
                    networkLookups += 1
                    XCTAssertEqual(chainID, Int(hexString: scenario.selectedChainID ?? network.chainIdHexString), scenario.name)
                    return scenario.network.map { .resolved(ResolvedEthereumNetwork(network: $0, source: .custom)) } ?? .missing
                }
            )

            let result = await finalizer.attempt(consent: authorization)
            let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
            let errorCode = await store.completedErrorCode(handle: snapshot.handle)

            XCTAssertEqual(catalogRefreshes,
                           scenario.selection.contains { $0.coin == .ethereum } && scenario.network != nil ? 2 : 1,
                           scenario.name)
            let expectedNetworkLookups = scenario.selection.contains { $0.coin == .ethereum }
                ? (scenario.network != nil ? 2 : 1) : 0
            XCTAssertEqual(networkLookups, expectedNetworkLookups, scenario.name)
            XCTAssertEqual(result, .responseReady, scenario.name)
            XCTAssertEqual(executionCount, scenario.allowed ? 1 : 0, scenario.name)
            XCTAssertEqual(committed, scenario.allowed, scenario.name)
            XCTAssertEqual(errorCode, scenario.allowed ? 4001 : -32603, scenario.name)
        }
    }

    func testNativeFinalizerOverlappingAttemptPreservesExecutingConsent() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 815, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let consent = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
        )
        let refreshStarted = expectation(description: "first attempt is refreshing the catalog")
        let refreshGate = makeGate()
        let signingAccess = PopupSigningProbe()
        var refreshes = 0
        var signerCreations = 0
        var executions = 0
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    executions += 1
                    guard let signer,
                          case .success(.response(let signed)) = await signer.sign(),
                          signed.executionID == permit.executionID else {
                        XCTFail("The original attempt must retain its signing authorization")
                        return .rollback
                    }
                    return .completed(signed)
                })
            ),
            refreshWalletCatalog: {
                refreshes += 1
                refreshStarted.fulfill()
                await refreshGate.wait()
                return WalletReviewCatalog(account: popupTestAccount())
            },
            makeSigningPreparation: { signingAuthorization in
                signerCreations += 1
                let session = makeWalletSigningPreparationForTesting(
                    scope: signingAuthorization,
                    isCurrent: { true },
                    sign: { operation, _ in await signingAccess.sign(operation) },
                    retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                    commit: .native
                )
                return session
            },
            networkResolver: { _ in
                XCTFail("Message signing must not resolve a network")
                return .missing
            }
        )
        let first = Task { await finalizer.attempt(consent: consent) }
        await fulfillment(of: [refreshStarted], timeout: 1)
        XCTAssertTrue(consent.authorizationIsAvailable)

        let overlapping = await finalizer.attempt(consent: consent)

        XCTAssertEqual(overlapping, .pending)
        XCTAssertTrue(consent.authorizationIsAvailable)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(signerCreations, 1)
        XCTAssertEqual(executions, 0)
        XCTAssertTrue(signingAccess.operations.isEmpty)
        refreshGate.resolve(())
        let completed = await first.value
        let response = await store.response(handle: snapshot.handle)
        let events = await store.events()

        XCTAssertEqual(completed, .responseReady)
        XCTAssertNotNil(response?["result"] as? String)
        XCTAssertNil(response?["error"])
        XCTAssertFalse(consent.authorizationIsAvailable)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(signerCreations, 1)
        XCTAssertEqual(executions, 1)
        XCTAssertEqual(signingAccess.operations.count, 1)
        XCTAssertEqual(signingAccess.retirementCount, 1)
        XCTAssertEqual(events, ["nativeClaim", "complete"])
    }

    func testNativeCancellationAfterClaimRetiresConsentBeforePreparation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(
            popupSnapshot(
                id: 817, provider: .ethereum, method: "signPersonalMessage"
            ), in: store)
        let consent = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
        )
        await store.observeNextClaim { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("Canceled claim must not execute")
                    return .rollback
                })),
            refreshWalletCatalog: {
                XCTFail("Canceled claim must not refresh the catalog")
                return nil
            },
            makeSigningPreparation: { authorization in
                XCTFail("Canceled claim must not construct a session")
                return makeSourceWalletSigningPreparationForTesting(authorization)
            }
        )
        let task = Task { await finalizer.attempt(consent: consent) }
        let result = await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(result, .interruptionRequired)
        XCTAssertFalse(consent.authorizationIsAvailable)
        let repeated = await finalizer.attempt(consent: consent)
        XCTAssertEqual(repeated, .responseReady)
        let events = await store.events()
        XCTAssertEqual(events, ["nativeClaim", "abandon"])
    }

    func testNativeFinalizerTerminalAndMissingRequestsDoNoPrivilegedWork() async throws {
        for missing in [false, true] {
            let consentStore = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 816, provider: .ethereum, method: "signPersonalMessage"
            ), in: consentStore)
            let consent = try await consentStore.prepareNativeApproval(
                handle: snapshot.handle,
                decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
            )
            let store: ApprovalStoreTestFixture
            if missing {
                store = try makeStore()
            } else {
                store = consentStore
                let receipt = try XCTUnwrap(consent.nativeReceipt)
                let rejected = await store.bridge.rejectNativeDelivery(
                    handle: snapshot.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
                )
                XCTAssertEqual(rejected, .persisted)
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("A terminal or missing request cannot execute")
                        return .rollback
                    })
                ),
                refreshWalletCatalog: {
                    XCTFail("A terminal or missing request cannot refresh wallet authority")
                    return nil
                },
                    makeSigningPreparation: { signingAuthorization in
                    XCTFail("A terminal or missing request cannot create a signer")
                    return makeWalletSigningPreparationForTesting(
                        scope: signingAuthorization,
                        isCurrent: { true },
                        sign: { _, _ in .failure(.failedToSign) },
                        commit: .native
                    )
                },
                networkResolver: { _ in
                    XCTFail("A terminal or missing request cannot resolve a network")
                    return .missing
                }
            )
            let loadsBefore = await store.loadCount()
            XCTAssertTrue(consent.authorizationIsAvailable)

            let result = await finalizer.attempt(consent: consent)
            let loadsAfter = await store.loadCount()
            let events = await store.events()

            XCTAssertEqual(result, .responseReady)
            XCTAssertFalse(consent.authorizationIsAvailable)
            XCTAssertEqual(loadsAfter, loadsBefore)
            XCTAssertTrue(events.isEmpty)
        }
    }

    func testNativeFinalizerExecutesMatchingDecisionExactlyOnce() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 130,
            provider: .ethereum,
            revisions: popupRevisions(ethereum: 4, solana: 2)
        ), in: store)
        let account = popupTestAccount()
        let access = WalletReviewCatalog(account: account)
        var refreshes = 0
        var preparations = 0
        let network = popupTransactionNetwork()
        let decision = DappApprovalDecision.accountSelection(.init(
            accounts: [.init(walletID: "wallet", account: account)],
            ethereumNetwork: network
        ))
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: decision
        )

        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            XCTAssertNil(walletAccess)
            XCTAssertNil(approval.signingAccount)
            guard case .accountSelection(_, let selection) = approval.kind else {
                XCTFail("Expected account selection")
                return approvedFailureForTesting(.internalError, permit: permit)
            }
            XCTAssertEqual(selection.accounts, access.orderedAccounts)
            XCTAssertEqual(selection.network, network)
            await store.record("resolve")
            return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
        }) { request, walletAccess in
            preparations += 1
            XCTAssertEqual(walletAccess.identity, access.identity)
            return .approval(.selectAccount(SelectAccountAction(
                coinType: .ethereum,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: network
            )))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: {
                refreshes += 1
                return access
            },
                makeSigningPreparation: { signingAuthorization in
                XCTFail("Account selection must not create a signer")
                return makeWalletSigningPreparationForTesting(
                    scope: signingAuthorization,
                    isCurrent: { true },
                    sign: { _, _ in .failure(.failedToSign) },
                    commit: .native
                )
            },
            networkResolver: { chainID in
                chainID == network.chainId ? .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) : .missing
            }
        )

        let result = await finalizer.attempt(consent: authorization)
        XCTAssertEqual(refreshes, 2)
        let second = await finalizer.attempt(consent: authorization)
        let events = await store.events()
        let committed = await store.completedApprovalWasCommitted(
            handle: snapshot.handle
        )

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(second, .responseReady)
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(events, ["nativeClaim", "resolve", "complete"])
        XCTAssertTrue(committed)
    }

    func testNativeFinalizerExecutesDeliveredApprovalWithoutWorkerTrigger()
        async throws {
        let now = Date(timeIntervalSince1970: 2_050_000_000)
        let nativeClock = TestClock(date: now)
        let store = try makeStore(clock: { nativeClock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 138,
            provider: .ethereum, method: "signPersonalMessage",
            revisions: popupRevisions(ethereum: 4, solana: 2)
        ), in: store)
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
        )

        nativeClock.setDate(now)
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(),
                clock: { now }
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
            networkResolver: popupApprovalNetwork
        )

        let result = await finalizer.attempt(consent: authorization)
        let second = await finalizer.attempt(consent: authorization)
        let events = await store.events()

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(second, .responseReady)
        XCTAssertEqual(events, ["nativeClaim", "complete"])
    }

    func testNativeFinalizerDistinguishesMissingAndChangedReviewedRPCEndpoint() async throws {
        for routeIsMissing in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 139, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let reviewedNetwork = ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom)
            let execution = try await popupTransactionDecision()
            let consent = try await store.prepareNativeApproval(
                handle: snapshot.handle, decision: .transaction(execution)
            )
            let changedNetwork = EthereumNetwork(
                chainId: reviewedNetwork.network.chainId, name: reviewedNetwork.network.name,
                symbol: reviewedNetwork.network.symbol,
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://other-rpc.example")!),
                isTestnet: reviewedNetwork.network.isTestnet,
                mightShowPrice: reviewedNetwork.network.mightShowPrice,
                explorer: reviewedNetwork.network.explorer
            )
            var catalogRefreshes = 0
            var transactionLookups = 0
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("A missing or changed route must not execute")
                        return .rollback
                    })
                ),
                refreshWalletCatalog: {
                    catalogRefreshes += 1
                    return WalletReviewCatalog(account: popupTestAccount())
                },
                    makeSigningPreparation: { signingAuthorization in
                        self.unusedSigningSession(authorization: signingAuthorization)
                },
                networkResolver: { chainID in
                    transactionLookups += 1
                    XCTAssertEqual(chainID, reviewedNetwork.network.chainId)
                    return routeIsMissing ? .missing : .resolved(ResolvedEthereumNetwork(network: changedNetwork, source: .custom))
                }
            )
            let result = await finalizer.attempt(consent: consent)
            let error = await store.completedErrorCode(handle: snapshot.handle)
            let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
            let events = await store.events()
            XCTAssertEqual(result, .responseReady)
            XCTAssertEqual(error, routeIsMissing ? ProviderResponseError.internalErrorCode : 4100)
            XCTAssertEqual(catalogRefreshes, routeIsMissing ? 1 : 2)
            XCTAssertEqual(transactionLookups, routeIsMissing ? 1 : 2)
            XCTAssertEqual(events, ["nativeClaim", "complete"])
            XCTAssertFalse(committed)
        }
    }

    func testNativeFinalizerMissingSigningAccountPreservesProviderDenialAndSolanaRevocation() async throws {
        let cases: [(InpageProvider, String, Int)] = [
            (.ethereum, "signPersonalMessage", ProviderResponseError.internalErrorCode),
            (.ethereum, "signTransaction", 4100),
            (.solana, "signMessage", 4100),
        ]
        for (provider, method, expectedError) in cases {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 815, provider: provider, method: method), in: store)
            let account = provider == .ethereum ? popupTestAccountDescriptor()
                : WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount())
            let decision: DappApprovalDecision = method == "signTransaction"
                ? .transaction(try await popupTransactionDecision())
                : .message(.init(approvedAccount: account, solanaCluster: nil))
            let consent = try await store.prepareNativeApproval(handle: snapshot.handle, decision: decision)
            guard case .snapshot(let before) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the reviewed grant") }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("A removed account must not execute")
                        return .rollback
                    })
                ),
                refreshWalletCatalog: { WalletReviewCatalog(accounts: []) },
                    makeSigningPreparation: { signingAuthorization in
                        self.unusedSigningSession(authorization: signingAuthorization)
                },
                networkResolver: popupApprovalNetwork
            )
            let result = await finalizer.attempt(consent: consent)
            let storedResponse = await store.response(handle: snapshot.handle)
            let response = try XCTUnwrap(storedResponse)
            XCTAssertEqual(result, .responseReady)
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, expectedError)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
            guard case .snapshot(let after) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the final authority") }
            if provider == .solana {
                XCTAssertEqual(response["authorizationFailure"] as? Bool, true)
                XCTAssertEqual(before.solanaAccount, account)
                XCTAssertNil(after.solanaAccount)
                XCTAssertGreaterThan(after.version.revisions.solana, before.version.revisions.solana)
            } else {
                XCTAssertEqual(response["authorizationFailure"] as? Bool, false)
                XCTAssertEqual(after.ethereumAccount, before.ethereumAccount)
                XCTAssertEqual(after.version, before.version)
            }
        }
    }

    func testNativeFinalizerPreservesGrantWhenSigningAccountIsKnownButUnavailable() async throws {
        for provider in [InpageProvider.ethereum, .solana] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 816, provider: provider,
                method: provider == .ethereum ? "signPersonalMessage" : "signMessage"
            ), in: store)
            let account = provider == .ethereum ? popupTestAccountDescriptor()
                : WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount())
            let consent = try await store.prepareNativeApproval(
                handle: snapshot.handle,
                decision: .message(.init(approvedAccount: account, solanaCluster: nil))
            )
            let available = WalletReviewCatalog(accounts: [account.specificAccount])
            let unavailable = WalletReviewCatalog(
                identity: available.identity, orderedAccounts: [], knownAccounts: [account]
            )
            guard case .snapshot(let before) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the reviewed grant") }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("An unavailable signing account must not execute")
                        return .rollback
                    })
                ),
                refreshWalletCatalog: { unavailable },
                    makeSigningPreparation: { signingAuthorization in
                        self.unusedSigningSession(authorization: signingAuthorization)
                }
            )
            let result = await finalizer.attempt(consent: consent)
            let response = await store.response(handle: snapshot.handle)
            guard case .snapshot(let after) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the retained grant") }
            XCTAssertEqual(result, .reviewRequired)
            XCTAssertNil(response)
            XCTAssertEqual(after.version, before.version)
            XCTAssertEqual(after.ethereumAccount, before.ethereumAccount)
            XCTAssertEqual(after.solanaAccount, before.solanaAccount)
            XCTAssertFalse(consent.authorizationIsAvailable)
            let repeated = await finalizer.attempt(consent: consent)
            let events = await store.events()
            XCTAssertEqual(repeated, .reviewRequired)
            XCTAssertEqual(events, ["nativeClaim", "returnToReview"])
        }
    }

    func testNativeFinalizerRequiresFreshConsentAfterWalletRefreshFailure() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 136,
            provider: .ethereum,
            revisions: popupRevisions(ethereum: 4, solana: 2)
        ), in: store)
        let account = popupTestAccount()
        let network = popupTransactionNetwork()
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .accountSelection(.init(
                accounts: [.init(walletID: "wallet", account: account)],
                ethereumNetwork: network
            ))
        )

        var refreshes = 0
        var preparations = 0
        var resolves = 0
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            guard case .accountSelection = approval.kind else {
                XCTFail("Expected account selection")
                return approvedFailureForTesting(.internalError, permit: permit)
            }
            resolves += 1
            await store.record("resolve")
            return ApprovedCompletion.accountSelection(permit: permit).map(ApprovedExecutionResult.completed) ?? .rollback
        }) { request in
            preparations += 1
            return .approval(.selectAccount(SelectAccountAction(
                coinType: .ethereum,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: network
            )))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: {
                refreshes += 1
                return refreshes == 1 ? nil : WalletReviewCatalog(account: account)
            },
            networkResolver: { chainID in
                chainID == network.chainId ? .resolved(ResolvedEthereumNetwork(network: network, source: .custom)) : .missing
            }
        )

        let first = await finalizer.attempt(consent: authorization)
        guard case .found(let retained) = await store.load(
            handle: snapshot.handle
        ) else { return XCTFail("Expected a request retained for fresh review") }
        let firstErrorCode = await store.completedErrorCode(
            handle: snapshot.handle
        )
        let firstEvents = await store.events()

        XCTAssertEqual(first, .reviewRequired)
        XCTAssertEqual(retained.phase, .queued)
        XCTAssertEqual(retained.nativeDeliveryReceipt, authorization.nativeReceipt)
        XCTAssertNil(firstErrorCode)
        XCTAssertEqual(firstEvents, ["nativeClaim", "returnToReview"])
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(resolves, 0)
        XCTAssertFalse(authorization.authorizationIsAvailable)

        let repeated = await finalizer.attempt(consent: authorization)
        XCTAssertEqual(repeated, .reviewRequired)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(resolves, 0)

        let freshConsent = try await store.prepareNativeApproval(
            handle: snapshot.handle, decision: authorization.decision
        )
        XCTAssertFalse(freshConsent.sharesAuthorization(with: authorization))
        let retried = await finalizer.attempt(consent: freshConsent)
        let finalEvents = await store.events()
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)

        XCTAssertEqual(retried, .responseReady)
        XCTAssertEqual(refreshes, 3)
        XCTAssertEqual(preparations, 0)
        XCTAssertEqual(resolves, 1)
        XCTAssertEqual(finalEvents, ["nativeClaim", "returnToReview", "nativeClaim", "resolve", "complete"])
        XCTAssertTrue(committed)
    }

    func testNativeFinalizerNeverResendsAfterAmbiguousCheckpointFailure() async throws {
        for committedBeforeFailure in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 179, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let authorization = try await store.prepareNativeApproval(
                handle: snapshot.handle, decision: .transaction(try await popupTransactionDecision())
            )
            await store.failNextCheckpoint(afterWriting: committedBeforeFailure)
            var sends = 0
            var executions = 0
            var signerCreations = 0
            let signingAccess = PopupSigningProbe()
            let request = try XCTUnwrap(snapshot.request)
            let notSubmitted = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: request)
                .markingApprovalCommitted()
            let sender = PopupBroadcastSender { _, _ in
                        sends += 1
                        return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))

        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        executions += 1
                        guard let signer,
                              case .success(.broadcast(let signed)) = await signer.sign() else {
                            XCTFail("Expected signing before the checkpoint attempt")
                            return .rollback
                        }
                        return .broadcast(signed)
                    }) { _ in
                        .approval(popupTransactionAction())
                    },
                        broadcaster: sender),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                    makeSigningPreparation: { signingAuthorization in
                    signerCreations += 1
                    XCTAssertEqual(signingAuthorization.handle, snapshot.handle)
                    XCTAssertEqual(signingAuthorization.approvedAccount, popupTestAccountDescriptor())
                    let session = makeWalletSigningPreparationForTesting(
                        scope: signingAuthorization,
                        isCurrent: { true },
                        sign: { operation, _ in await signingAccess.sign(operation) },
                        retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                        commit: .native
                    )
                    return session
                },
            networkResolver: popupApprovalNetwork
        )
            let result = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(result, .interruptionRequired)
            let storedResponse = await store.response(handle: snapshot.handle)
            let terminal = try XCTUnwrap(storedResponse)
            let expected = committedBeforeFailure ? notSubmitted : request.response(error: .approvalInterrupted)
            XCTAssertEqual(terminal as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            let repeated = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(repeated, .responseReady)
            XCTAssertEqual(executions, 1)
            XCTAssertEqual(signerCreations, 1)
            XCTAssertEqual(signingAccess.operations.count, 1)
            XCTAssertEqual(signingAccess.retirementCount, 1)
            XCTAssertEqual(sends, 0)
        }
    }

    func testCanceledNativeExecutionCannotCheckpointOrBroadcast() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 181, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle, decision: .transaction(try await popupTransactionDecision())
        )
        let started = expectation(description: "signing started")
        let gate = makeGate()
        var sends = 0
        let sender = PopupBroadcastSender { _, _ in sends += 1; return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, signer, permit in
                    let prepared = await popupPreparedBroadcast(permit: permit, signer: signer)
                    guard case .broadcast = prepared else {
                        XCTFail("Expected a signed broadcast before cancellation")
                        return .rollback
                    }
                    started.fulfill()
                    await gate.wait()
                    return prepared
                }) { _ in
                    .approval(popupTransactionAction())
                },
                    broadcaster: sender),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                makeSigningPreparation: { makeSourceWalletSigningPreparationForTesting($0) },
            networkResolver: popupApprovalNetwork
        )
        let task = Task { await finalizer.attempt(consent: authorization) }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        gate.resolve(())
        let result = await task.value
        XCTAssertEqual(result, .interruptionRequired)
        XCTAssertEqual(sends, 0)
        let events = await store.events()
        XCTAssertFalse(events.contains("checkpoint"))
        let repeated = await finalizer.attempt(consent: authorization)
        XCTAssertEqual(repeated, .responseReady)
    }

    func testNativeFinalizerFailureCannotExecuteAgain() async throws {
        for failure in ["authorization", "completion"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 180, provider: .ethereum, method: "signPersonalMessage"
            ), in: store)
            let authorization = try await store.prepareNativeApproval(
                handle: snapshot.handle, decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
            )
            if failure == "authorization" { await store.failNextAuthorization() }
            else { await store.failNextCompletion() }
            var executions = 0
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, _, permit in
                        executions += 1
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }) { _ in
                        .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    }
                ),
                refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                networkResolver: popupApprovalNetwork
            )
            let result = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(result, .interruptionRequired)
            let repeated = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(repeated, .responseReady)
            XCTAssertEqual(executions, failure == "authorization" ? 0 : 1)
        }
    }

    func testNativeFinalizerRejectsRevokedAuthorityBeforeResolve() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 131,
            provider: .ethereum, method: "signPersonalMessage",
            revisions: popupRevisions(ethereum: 3, solana: 8)
        ), in: store)
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .message(.init(approvedAccount: popupTestAccountDescriptor(), solanaCluster: nil))
        )

        _ = try XCTUnwrap(snapshot.request)
        let processor = CompactPopupProcessor { _ in
            XCTFail("Revision mismatch must not rematerialize or resolve")
            return .immediate(.failure(.internalError))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
            networkResolver: popupApprovalNetwork
        )

        await store.setAuthorityCurrent(false)
        let result = await finalizer.attempt(consent: authorization)
        XCTAssertEqual(result, .interruptionRequired)
        let events = await store.events()
        XCTAssertTrue(events.contains("nativeClaim"))
        XCTAssertFalse(events.contains("complete"))
    }

    func testNativeFinalizerEnforcesTransactionDecisionCutoff() async throws {
        let methods: [(InpageProvider, String)] = [
            (.ethereum, "signTransaction"),
            (.solana, "signTransaction"),
            (.solana, "signAllTransactions"),
            (.solana, "signAndSendTransaction"),
        ]
        let approvedAt = Date(timeIntervalSince1970: 2_100_000_000)
        let limit = ExtensionBridge.maximumTransactionDecisionAge
        for (provider, method) in methods {
            for age in [limit - 0.001, limit, limit + 1] {
                let label = "\(provider.rawValue) \(method) at \(age) seconds"
                let nativeClock = TestClock(date: approvedAt)
                let store = try makeStore(clock: { nativeClock.date })
                let account = provider == .ethereum ? popupTestAccount() : popupSolanaTestAccount()
                let descriptor = WalletAccountDescriptor(walletID: "wallet", account: account)
                let snapshot = try await enqueue(popupSnapshot(
                    id: 132, provider: provider, method: method,
                    revisions: popupRevisions(ethereum: 2, solana: 2)
                ), in: store)
                let decision: DappApprovalDecision
                if provider == .ethereum {
                    decision = .transaction(try await popupTransactionDecision())
                } else {
                    decision = .message(.init(
                        approvedAccount: descriptor,
                        solanaCluster: method == "signAndSendTransaction" ? .devnet : nil
                    ))
                }
                let authorization = try await store.prepareNativeApproval(
                    handle: snapshot.handle, decision: decision, approvedAt: approvedAt
                )
                nativeClock.setDate(approvedAt.addingTimeInterval(age))
                var catalogRefreshes = 0
                var signerCreations = 0
                var executions = 0
                let finalizer = makePopupNativeFinalizerForTesting(
                    store: store,
                    executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                            executions += 1
                            return approvedFailureForTesting(.userRejected, permit: permit)
                        }, handler: { _ in
                            XCTFail("Native finalization must use the original reviewed payload")
                            return .immediate(.failure(.internalError))
                        }),
                        clock: { nativeClock.date }
                    ),
                    refreshWalletCatalog: {
                        catalogRefreshes += 1
                        return WalletReviewCatalog(account: account)
                    },
                        makeSigningPreparation: { signingAuthorization in
                        signerCreations += 1
                        XCTAssertEqual(signingAuthorization.signingDeadline, approvedAt.addingTimeInterval(limit), label)
                        return makeWalletSigningPreparationForTesting(
                            scope: signingAuthorization,
                            isCurrent: { true },
                            sign: { _, _ in .failure(.failedToSign) },
                            commit: .native,
                            clock: { nativeClock.date }
                        )
                    },
                    networkResolver: popupApprovalNetwork
                )

                let result = await finalizer.attempt(consent: authorization)
                let errorCode = await store.completedErrorCode(handle: snapshot.handle)
                let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
                let fresh = age < limit
                let expectedCatalogRefreshes = fresh ? (provider == .ethereum ? 2 : 1) : 0
                XCTAssertEqual(result, .responseReady, label)
                XCTAssertEqual(catalogRefreshes, expectedCatalogRefreshes, label)
                XCTAssertEqual(signerCreations, 1, label)
                XCTAssertEqual(executions, fresh ? 1 : 0, label)
                XCTAssertEqual(errorCode, fresh ? 4001 : 4100, label)
                XCTAssertEqual(committed, fresh, label)
                if !fresh {
                    let events = await store.events()
                    XCTAssertEqual(events, ["nativeClaim", "complete"], label)
                }
            }
        }
    }

    func testNativeFinalizerRejectsFutureTransactionDecisionBeforeResolve() async throws {
        let now = Date(timeIntervalSince1970: 2_100_000_000)
        let nativeClock = TestClock(date: now)
        let store = try makeStore(clock: { nativeClock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 133,
            provider: .ethereum,
            method: "signTransaction",
            revisions: popupRevisions(ethereum: 2, solana: 1)
        ), in: store)
        let execution = try await popupTransactionDecision()
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .transaction(execution),
            approvedAt: now
        )

        nativeClock.setDate(now.addingTimeInterval(-1))
        _ = try XCTUnwrap(snapshot.request)
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    XCTFail("Future transaction decision must not be prepared")
                    return .immediate(.failure(.internalError))
                },
                clock: { nativeClock.date }
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
            networkResolver: popupApprovalNetwork
        )

        let result = await finalizer.attempt(consent: authorization)
        let events = await store.events()
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(
            handle: snapshot.handle
        )

        XCTAssertEqual(result, .interruptionRequired)
        XCTAssertTrue(events.isEmpty)
        XCTAssertNil(errorCode)
        XCTAssertFalse(committed)
    }

    func testNativeFinalizerRejectsFutureSolanaTransactionDecisions() async throws {
        let methods = [
            "signTransaction",
            "signAllTransactions",
            "signAndSendTransaction",
        ]
        for (offset, method) in methods.enumerated() {
            let now = Date(timeIntervalSince1970: 2_160_000_000)
            let nativeClock = TestClock(date: now)
            let store = try makeStore(clock: { nativeClock.date })
            let snapshot = try await enqueue(popupSnapshot(
                id: 150 + offset,
                provider: .solana,
                method: method,
                revisions: popupRevisions(ethereum: 1, solana: 2)
            ), in: store)
            let authorization = try await store.prepareNativeApproval(
                handle: snapshot.handle,
                decision: .message(.init(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount()), solanaCluster: method == "signAndSendTransaction" ? .devnet : nil)),
                approvedAt: now
            )

            nativeClock.setDate(now.addingTimeInterval(-1))
            _ = try XCTUnwrap(snapshot.request)
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                        XCTFail("Future \(method) decision must not be prepared")
                        return .immediate(.failure(.internalError))
                    },
                    clock: { nativeClock.date }
                ),
                refreshWalletCatalog: { WalletReviewCatalog(account: popupSolanaTestAccount()) },
                networkResolver: popupApprovalNetwork
            )

        let result = await finalizer.attempt(consent: authorization)
            let errorCode = await store.completedErrorCode(
                handle: snapshot.handle
            )
            XCTAssertEqual(result, .interruptionRequired, method)
            XCTAssertNil(errorCode, method)
            let events = await store.events()
            XCTAssertTrue(events.isEmpty, method)
        }
    }

    func testNativeFinalizerDoesNotAgeMessageSigning() async throws {
        let approvedAt = Date(timeIntervalSince1970: 2_170_000_000)
        let methods: [(InpageProvider, String)] = [
            (.ethereum, "signPersonalMessage"),
            (.solana, "signMessage"),
        ]
        for (provider, method) in methods {
            let nativeClock = TestClock(date: approvedAt)
            let store = try makeStore(clock: { nativeClock.date })
            let account = provider == .ethereum ? popupTestAccount() : popupSolanaTestAccount()
            let snapshot = try await enqueue(popupSnapshot(
                id: 160, provider: provider, method: method,
                revisions: popupRevisions(ethereum: 2, solana: 2)
            ), in: store)
            let authorization = try await store.prepareNativeApproval(
                handle: snapshot.handle,
                decision: .message(.init(
                    approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: account),
                    solanaCluster: nil
                )),
                approvedAt: approvedAt
            )
            nativeClock.setDate(approvedAt.addingTimeInterval(ExtensionBridge.maximumTransactionDecisionAge + 1))
            var executions = 0
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                        executions += 1
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }, handler: { _ in
                        XCTFail("Native finalization must use the original reviewed payload")
                        return .immediate(.failure(.internalError))
                    }),
                    clock: { nativeClock.date }
                ),
                refreshWalletCatalog: { WalletReviewCatalog(account: account) },
                    makeSigningPreparation: { signingAuthorization in
                    makeWalletSigningPreparationForTesting(
                        scope: signingAuthorization,
                        isCurrent: { true },
                        sign: { _, _ in .failure(.failedToSign) },
                        commit: .native,
                        clock: { nativeClock.date }
                    )
                },
                networkResolver: popupApprovalNetwork
            )

            let result = await finalizer.attempt(consent: authorization)
            let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
            let errorCode = await store.completedErrorCode(handle: snapshot.handle)
            XCTAssertEqual(result, .responseReady, method)
            XCTAssertEqual(executions, 1, method)
            XCTAssertEqual(errorCode, 4001, method)
            XCTAssertTrue(committed, method)
        }
    }

    func testNativeFinalizerRechecksTransactionAgeAfterRefreshingFacts() async throws {
        let nativeClock = TestClock(date: Date(timeIntervalSince1970: 2_200_000_000))
        let store = try makeStore(clock: { nativeClock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 134,
            provider: .ethereum,
            method: "signTransaction",
            revisions: popupRevisions(ethereum: 2, solana: 1)
        ), in: store)
        let transaction = popupReadyTransaction()
        let execution = try await popupTransactionDecision(transaction)
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .transaction(execution),
            approvedAt: nativeClock.date
        )

        var resolveCount = 0
        let network = popupTransactionNetwork()
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in
            return .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: .init(network: network, source: .custom),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                clock: { nativeClock.date }
            ),
            refreshWalletCatalog: {
                nativeClock.setDate(nativeClock.date.addingTimeInterval(ExtensionBridge.maximumTransactionDecisionAge + 1))
                return WalletReviewCatalog(account: popupTestAccount())
            },
                makeSigningPreparation: { signingAuthorization in
                    self.unusedSigningSession(authorization: signingAuthorization,
                    clock: { nativeClock.date }
                )
            },
            networkResolver: popupApprovalNetwork
        )

        let result = await finalizer.attempt(consent: authorization)
        let events = await store.events()
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(
            handle: snapshot.handle
        )

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(events, ["nativeClaim", "complete"])
        XCTAssertEqual(errorCode, 4100)
        XCTAssertEqual(resolveCount, 0)
        XCTAssertFalse(committed)
    }

    func testNativeFinalizerRechecksTransactionAgeAfterClaim() async throws {
        let nativeClock = TestClock(date: Date(timeIntervalSince1970: 2_300_000_000))
        let store = try makeStore(clock: { nativeClock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 135,
            provider: .ethereum,
            method: "signTransaction",
            revisions: popupRevisions(ethereum: 2, solana: 1)
        ), in: store)
        let transaction = popupReadyTransaction()
        let execution = try await popupTransactionDecision(transaction)
        let authorization = try await store.prepareNativeApproval(
            handle: snapshot.handle,
            decision: .transaction(execution),
            approvedAt: nativeClock.date
        )

        var resolveCount = 0
        let network = popupTransactionNetwork()
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in
            .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: .init(network: network, source: .custom),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        await store.observeNextClaim { _ in
            nativeClock.setDate(nativeClock.date.addingTimeInterval(
                ExtensionBridge.maximumTransactionDecisionAge + 1
            ))
        }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                clock: { nativeClock.date }
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                makeSigningPreparation: { signingAuthorization in
                    self.unusedSigningSession(authorization: signingAuthorization,
                    clock: { nativeClock.date }
                )
            },
            networkResolver: popupApprovalNetwork
        )

        let result = await finalizer.attempt(consent: authorization)
        let events = await store.events()
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(
            handle: snapshot.handle
        )

        XCTAssertEqual(result, .responseReady)
        XCTAssertEqual(events, ["nativeClaim", "complete"])
        XCTAssertEqual(errorCode, 4100)
        XCTAssertEqual(resolveCount, 0)
        XCTAssertFalse(committed)
    }

    func testNativeFinalizerRechecksSolanaTransactionAgeBeforeExecution() async throws {
        for advancesAtClaim in [false, true] {
            let nativeClock = TestClock(date: Date(timeIntervalSince1970: 2_350_000_000))
            let store = try makeStore(clock: { nativeClock.date })
            let snapshot = try await enqueue(popupSnapshot(
                id: advancesAtClaim ? 171 : 170,
                provider: .solana,
                method: "signTransaction",
                revisions: popupRevisions(ethereum: 1, solana: 2)
            ), in: store)
            let authorization = try await store.prepareNativeApproval(
                handle: snapshot.handle,
                decision: .message(.init(approvedAccount: WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount()), solanaCluster: nil)),
                approvedAt: nativeClock.date
            )

                var resolveCount = 0
            let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
                resolveCount += 1
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { _ in
                XCTFail("Native finalization must not prepare a second payload")
                return .immediate(.failure(.internalError))
            }
            if advancesAtClaim {
                await store.observeNextClaim { _ in
                    nativeClock.setDate(nativeClock.date.addingTimeInterval(
                        ExtensionBridge.maximumTransactionDecisionAge + 1
                    ))
                }
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                    clock: { nativeClock.date }
                ),
                refreshWalletCatalog: {
                    if !advancesAtClaim {
                        nativeClock.setDate(nativeClock.date.addingTimeInterval(ExtensionBridge.maximumTransactionDecisionAge + 1))
                    }
                    return WalletReviewCatalog(account: popupSolanaTestAccount())
                },
                    makeSigningPreparation: { signingAuthorization in
                        self.unusedSigningSession(authorization: signingAuthorization,
                        clock: { nativeClock.date }
                    )
                },
                networkResolver: popupApprovalNetwork
            )

        let result = await finalizer.attempt(consent: authorization)
            let errorCode = await store.completedErrorCode(
                handle: snapshot.handle
            )
            let committed = await store.completedApprovalWasCommitted(
                handle: snapshot.handle
            )
            XCTAssertEqual(result, .responseReady)
            XCTAssertEqual(resolveCount, 0)
            XCTAssertEqual(errorCode, 4100)
            XCTAssertFalse(committed)
        }
    }

    private func unusedSigningSession(
        authorization: WalletSigningScope,
        clock: @escaping @MainActor @Sendable () -> Date = Date.init
    ) -> WalletSigningPreparation {
        let session = makeWalletSigningPreparationForTesting(
            scope: authorization,
            sign: { _, _ in
                XCTFail("Unresolved approval must not use signing material")
                return .failure(.failedToSign)
            },
            commit: .native,
            clock: clock
        )
        addTeardownBlock {
            await MainActor.run { XCTAssertFalse(session.validateCurrent(), "Unused session must be invalidated") }
        }
        return session
    }
}
#endif

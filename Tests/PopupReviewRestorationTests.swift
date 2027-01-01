import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import Synchronization
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupReviewRestorationTests: XCTestCase, PopupTestSupport {
    func testCancelledTransactionAuthenticationPreservesEditsAndRequiresFreshApproval() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 721, provider: .ethereum, method: "signTransaction", transactionGas: "0x10000"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var reviewPreparations = 0
        var preparationInputs = [TransactionDraft]()
        var preparationGasChecks = [Bool]()
        var preparedGasLimits = [String?]()
        var authentications = 0
        var preflights = 0
        var executedTransactions = [TransactionDraft]()
        let signing = PopupSigningProbe()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                authentications += 1
                guard authentications > 1 else { return .canceled }
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await signing.sign(operation) },
                    retireSigningMaterial: { signing.retireSigningMaterial() }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { transaction, forceGasCheck, _ in
                    let source = PopupPreparationSource()
                    preparationInputs.append(transaction)
                    preparationGasChecks.append(forceGasCheck)
                    var prepared = popupPreparedTransaction(transaction)
                    prepared.gas = forceGasCheck ? "0x10000" : "0x5208"
                    preparedGasLimits.append(prepared.gas)
                    source.estimate(popupTransactionEstimate())
                    source.yieldPreparedFields(prepared, includingNonce: transaction.nonce == nil)
                    source.ready()
                    return source.stream
                },
                preflight: { transaction, _ in
                    preflights += 1
                    return .safe(popupTransactionEstimate())
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, approval, signer, permit in
                    guard case .signing(_, .ethereumTransaction(let checked, _)) = approval.kind else {
                        return .rollback
                    }
                    executedTransactions.append(checked.transaction)
                    return await popupPreparedBroadcast(permit: permit, signer: signer)
                }) { _ in
                    reviewPreparations += 1
                    return .approval(popupTransactionAction(gas: "0x10000"))
                },
                broadcaster: PopupBroadcastSender { _, _ in .notSubmitted(.ethereum(.rpc(.notSubmitted))) }
            )
        )
        let initialToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: initialToken,
            payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: editedToken, payload: [:]
        )

        let cancelled = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(cancelled["state"] as? String, "review")
        XCTAssertNil(cancelled["error"])
        XCTAssertEqual(reviewPreparations, 1)
        XCTAssertEqual(preflights, 0)
        XCTAssertTrue(executedTransactions.isEmpty)
        XCTAssertTrue(signing.operations.isEmpty)
        let review = try XCTUnwrap(cancelled["review"] as? [String: Any])
        let freshToken = try XCTUnwrap(review["reviewToken"] as? String)
        let editor = try XCTUnwrap(review["editor"] as? [String: Any])
        XCTAssertNotEqual(freshToken, editedToken)
        XCTAssertEqual(editor["nonce"] as? String, "7")
        XCTAssertEqual(editor["gasPriceGwei"] as? String, "0.000000025")
        XCTAssertEqual(editor as NSDictionary, (edited["review"] as? [String: Any])?["editor"] as? NSDictionary)
        let polled = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(polled["state"] as? String, "review")
        XCTAssertEqual((polled["review"] as? [String: Any])?["reviewToken"] as? String, freshToken)
        XCTAssertEqual(reviewPreparations, 1)
        XCTAssertEqual(preparationInputs.count, 2)
        XCTAssertEqual(preparationGasChecks, [false, true])
        XCTAssertEqual(preparedGasLimits, ["0x5208", "0x10000"])

        let staleApproval = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        let staleEdit = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: editedToken,
            payload: ["mode": "custom", "nonce": "8", "gasPriceGwei": "0.00000003"]
        ), profileIdentifier: nil)
        XCTAssertEqual(staleApproval["status"] as? String, "ignored")
        XCTAssertEqual(staleEdit["status"] as? String, "ignored")
        let retainedReview = try XCTUnwrap(staleEdit["review"] as? [String: Any])
        XCTAssertEqual(retainedReview["reviewToken"] as? String, freshToken)
        XCTAssertEqual(retainedReview["editor"] as? NSDictionary, editor as NSDictionary)
        XCTAssertEqual(authentications, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])

        let completed = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: freshToken,
            payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(preflights, 1)
        XCTAssertEqual(signing.operations.count, 1)
        XCTAssertEqual(executedTransactions.count, 1)
        let signedTransaction = try XCTUnwrap(executedTransactions.first)
        XCTAssertEqual(signedTransaction.decimalNonceString, "7")
        XCTAssertFalse(signedTransaction.nonceIsAutomatic)
        XCTAssertEqual(signedTransaction.gasLimitValue, 65_536)
        XCTAssertEqual(signedTransaction.preparedFee, .legacy(gasPrice: 25))
        XCTAssertEqual(signedTransaction.feeProvenance.gasPrice, .manual)
        XCTAssertEqual(reviewPreparations, 1)
        let completedEvents = await store.events()
        XCTAssertEqual(completedEvents, ["claim", "abandon", "claim", "checkpoint", "complete"])
    }

    func testFreshTransactionSessionUsesCurrentSuggestedNonce() async throws {
        var transaction = popupReadyTransaction()
        transaction.nonce = nil
        let network = popupTransactionNetwork()
        let action = SendTransactionAction(
            transaction: transaction, resolvedNetwork: .init(network: network, source: .custom),
            walletId: "wallet", account: popupTestAccount()
        )
        let pendingNonce = LockedTestValue("0x5")
        let operations = TransactionApprovalOperations(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                var prepared = transaction
                prepared.nonce = prepared.nonce ?? pendingNonce.value
                source.estimate(popupTransactionEstimate())
                source.yieldPreparedFields(prepared)
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()
                XCTFail("Cancelled authentication must not start preflight")
                return try await source.value(cancellation: nil)
            }
        )
        let original = PopupTransactionSession(action: action, operations: operations)
        original.start()
        await settleTransactionPreparation(original)
        XCTAssertEqual(original.snapshot.transaction.decimalNonceString, "5")
        let token = try XCTUnwrap(original.reserveForPreflight())
        XCTAssertTrue(original.releaseReservation(token))
        pendingNonce.value = "0x6"
        let restored = PopupTransactionSession(action: action, operations: operations)
        restored.start()
        await settleTransactionPreparation(restored)
        XCTAssertEqual(restored.snapshot.transaction.decimalNonceString, "6")
        XCTAssertEqual(restored.snapshot.suggestedNonce, "6")
        XCTAssertTrue(restored.applyEdits(.suggested, chain: network))
        XCTAssertEqual(restored.snapshot.transaction.decimalNonceString, "6")
    }

    func testAuthenticationCancellationRebuildsReviewWhenNetworkChanges() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 722, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let originalNetwork = popupTransactionNetwork()
        let replacementNetwork = EthereumNetwork(
            chainId: originalNetwork.chainId, name: "Replacement RPC", symbol: originalNetwork.symbol,
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://replacement-rpc.example")!),
            isTestnet: true, mightShowPrice: false, explorer: nil
        )
        var network = ResolvedEthereumNetwork(network: originalNetwork, source: .custom)
        var reviewPreparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, _ in
                network = ResolvedEthereumNetwork(network: replacementNetwork, source: .custom)
                return .canceled
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: { $0 == network.network.chainId ? .resolved(network) : .missing },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("Cancelled authentication must not execute")
                    return .rollback
                }) { _ in
                    reviewPreparations += 1
                    return .approval(.approveTransaction(.init(
                        transaction: popupReadyTransaction(), resolvedNetwork: network,
                        walletId: "wallet", account: popupTestAccount()
                    )))
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)

        let response = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: editedToken, payload: [:]
        ), profileIdentifier: nil)
        let review = try XCTUnwrap(response["review"] as? [String: Any])
        let editor = try XCTUnwrap(review["editor"] as? [String: Any])
        XCTAssertEqual(response["state"] as? String, "review")
        XCTAssertNotEqual(review["reviewToken"] as? String, editedToken)
        XCTAssertEqual(review["networkName"] as? String, ApprovalTextSanitizer.networkLabel(replacementNetwork))
        XCTAssertEqual(editor["nonce"] as? String, "0")
        XCTAssertEqual(editor["gasPriceGwei"] as? String, "0.00000001")
        XCTAssertNil(review["manualNonce"])
        let observer = await store.makeObserverBridge()
        guard case .found(let pending) = await observer.load(handle: snapshot.handle) else { throw CocoaError(.fileReadUnknown) }
        XCTAssertEqual(pending.phase, .queued)
        XCTAssertEqual(try XCTUnwrap(pending.requestBinding), try XCTUnwrap(snapshot.requestBinding))
        XCTAssertEqual(reviewPreparations, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testAuthenticationCancellationRechecksNetworkAfterRestorationCatalogRead() async throws {
        for change in LateRestorationNetworkChange.allCases {
            try await assertRestorationRechecksNetworkAfterCatalogRead(change: change, cancelAuthentication: true)
        }
    }

    func testFeeCorrectionRejectsNetworkChangesDuringRestorationCatalogRead() async throws {
        for change in [LateRestorationNetworkChange.replacement, .removal] {
            try await assertRestorationRechecksNetworkAfterCatalogRead(change: change, cancelAuthentication: false)
        }
    }

    private enum LateRestorationNetworkChange: CaseIterable {
        case unchanged, replacement, removal
    }

    private func assertRestorationRechecksNetworkAfterCatalogRead(
        change: LateRestorationNetworkChange,
        cancelAuthentication: Bool
    ) async throws {
        let label = "\(cancelAuthentication ? "Cancelled authentication" : "Fee correction"), \(change)"
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 737, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let originalNetwork = popupTransactionNetwork()
        let replacementNetwork = EthereumNetwork(
            chainId: originalNetwork.chainId, name: "Replacement RPC", symbol: originalNetwork.symbol,
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://replacement-rpc.example")!),
            isTestnet: true, mightShowPrice: false, explorer: nil
        )
        var network: ResolvedEthereumNetwork? = .init(network: originalNetwork, source: .custom)
        let entered = expectation(description: "Late restoration catalog read suspended: \(label)")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        var restoringReview = false
        var restorationCatalogReads = 0
        var reviewPreparations = 0
        var authentications = 0
        var preflights = 0
        var executions = 0
        let signing = PopupSigningProbe()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if restoringReview {
                    restorationCatalogReads += 1
                    if restorationCatalogReads == 2 {
                        entered.fulfill()
                        await release.wait()
                    }
                }
                return catalog
            }) { _, authorization in
                authentications += 1
                if cancelAuthentication {
                    restoringReview = true
                    return .canceled
                }
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await signing.sign(operation) },
                    retireSigningMaterial: { signing.retireSigningMaterial() }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: .init(
                prepare: popupImmediateTransactionOperations().prepare,
                preflight: { transaction, _ in
                    preflights += 1
                    restoringReview = true
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    return .walletManagedUpdated(
                        .init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance),
                        popupTransactionEstimate()
                    )
                }
            ),
            approvalNetworkResolver: { _ in network.map(ApprovalNetworkResolution.resolved) ?? .missing },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                executions += 1
                XCTFail("Interrupted approval must not execute: \(label)")
                return .rollback
            }) { _ in
                reviewPreparations += 1
                guard let network else { return .immediate(.failure(.internalError)) }
                return .approval(.approveTransaction(.init(
                    transaction: popupReadyTransaction(), resolvedNetwork: network,
                    walletId: "wallet", account: popupTestAccount()
                )))
            })
        )
        var token = try await materializeToken(controller: controller, snapshot: snapshot)
        if cancelAuthentication {
            let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
                subject: "applyTransactionEdits", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
            ), profileIdentifier: nil)
            token = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        }
        let request = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let pending = Task { try await controller.dispatchPreparedJSON(request: request, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(restorationCatalogReads, 2, label)
        switch change {
        case .unchanged: break
        case .replacement: network = .init(network: replacementNetwork, source: .custom)
        case .removal: network = nil
        }
        release.resolve(())
        let response = try await pending.value
        XCTAssertEqual(response["status"] as? String, "ok", label)
        if !cancelAuthentication {
            XCTAssertEqual(response["state"] as? String, "error", label)
            XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"], label)
            XCTAssertNil(response["review"], label)
            let repeated = await controller.dispatchJSON(request: request, profileIdentifier: nil)
            XCTAssertEqual(repeated["status"] as? String, "ignored", label)
            XCTAssertEqual(repeated["state"] as? String, "error", label)
            XCTAssertNil(repeated["review"], label)
            XCTAssertEqual(reviewPreparations, 1, label)
        } else if change == .removal {
            XCTAssertNil(response["review"], label)
            try await waitForEvent("complete", store: store)
            let errorCode = await store.completedErrorCode(handle: snapshot.handle)
            XCTAssertEqual(errorCode, ProviderResponseError.internalErrorCode, label)
            let terminal = await controller.dispatchJSON(request: try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ), profileIdentifier: nil)
            XCTAssertEqual(terminal["state"] as? String, "missing", label)
            XCTAssertEqual(reviewPreparations, 2, label)
        } else {
            XCTAssertEqual(response["state"] as? String, "review", label)
            let review = try XCTUnwrap(response["review"] as? [String: Any])
            let editor = try XCTUnwrap(review["editor"] as? [String: Any])
            XCTAssertNotEqual(review["reviewToken"] as? String, token, label)
            let displayedNetwork = change == .unchanged ? originalNetwork : replacementNetwork
            XCTAssertEqual(review["networkName"] as? String, ApprovalTextSanitizer.networkLabel(displayedNetwork), label)
            XCTAssertEqual(editor["nonce"] as? String, change == .unchanged ? "7" : "0", label)
            XCTAssertEqual(editor["gasPriceGwei"] as? String,
                           change == .unchanged ? "0.000000025" : "0.00000001", label)
            XCTAssertEqual(reviewPreparations, change == .unchanged ? 1 : 2, label)
        }
        let events = await store.events()
        XCTAssertEqual(events, cancelAuthentication && change == .removal
                       ? ["claim", "abandon", "complete"] : ["claim", "abandon"], label)
        XCTAssertEqual(authentications, 1, label)
        XCTAssertEqual(preflights, cancelAuthentication ? 0 : 1, label)
        XCTAssertEqual(executions, 0, label)
        XCTAssertTrue(signing.operations.isEmpty, label)
        XCTAssertEqual(signing.retirementCount, cancelAuthentication ? 0 : 1, label)
    }

    func testAuthenticationCancellationRebuildsReviewWhenCatalogChangesDuringNetworkLookup() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 731, provider: .ethereum, method: "signTransaction"
        ), in: store)
        var catalog = WalletReviewCatalog(account: popupTestAccount())
        let entered = expectation(description: "Restoration network lookup suspended")
        let release = TestGate<ApprovalNetworkResolution>()
        defer { release.resolve(.unavailable) }
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, _ in .canceled },
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: { _ in
                entered.fulfill()
                return await release.wait()
            },
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Cancelled authentication must not execute")
                return .rollback
            }) { _ in
                preparations += 1
                return .approval(popupTransactionAction())
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let request = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                                      requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let pending = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        catalog = WalletReviewCatalog(account: popupTestAccount())
        release.resolve(popupApprovalNetwork(chainID: popupTransactionNetwork().chainId))
        let response = await pending.value
        XCTAssertEqual(response["state"] as? String, "review")
        let review = try XCTUnwrap(response["review"] as? [String: Any])
        XCTAssertNotEqual(review["reviewToken"] as? String, token)
        XCTAssertEqual(preparations, 2)
    }

    func testAuthenticationCancellationRebuildsReviewWhenWalletAuthorityChanges() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 730, provider: .ethereum, method: "signTransaction"
        ), in: store)
        var catalog = WalletReviewCatalog(account: popupTestAccount())
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, _ in
                catalog = WalletReviewCatalog(account: popupTestAccount())
                return .canceled
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Canceled authentication must not execute")
                return .rollback
            }) { _ in
                preparations += 1
                return .approval(popupTransactionAction())
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        let response = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: editedToken, payload: [:]
        ), profileIdentifier: nil)
        let review = try XCTUnwrap(response["review"] as? [String: Any])
        let editor = try XCTUnwrap(review["editor"] as? [String: Any])
        XCTAssertEqual(response["state"] as? String, "review")
        XCTAssertNotEqual(review["reviewToken"] as? String, editedToken)
        XCTAssertEqual(editor["nonce"] as? String, "0")
        XCTAssertEqual(editor["gasPriceGwei"] as? String, "0.00000001")
        XCTAssertEqual(preparations, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testCustomNetworkRetryWaitsForFreshStorageBeforeReviewingOrRejecting() async throws {
        for removed in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 723, provider: .ethereum, method: "signTransaction"
            ), in: store)
            var definition = popupTestNetwork()
            definition.chainId = "0xa"
            let networks = CustomNetworkSnapshot(records: [definition])
            let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
            let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
            let resolver = NetworkResolver(
                catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
                customSnapshot: { cache.snapshot() }
            )
            let resolve: @Sendable (Int) -> ApprovalNetworkResolution = { chainID in
                resolver.approvalResolution(chainId: chainID, freshCustomSnapshot: { cache.refreshSnapshot() })
            }
            let processor = requestProcessorForTesting(ethereumNetworkResolver: resolve)
            let admission = DappRequestAdmission(store: store, requestProcessor: processor)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let signingAccess = PopupSigningProbe()
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                    storage.withLock { $0 = .unavailable }
                    return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await signingAccess.sign(operation) },
                        retireSigningMaterial: { signingAccess.retireSigningMaterial() }
                    ))
                },
                loadsTransactionContext: false,
                transactionApprovalOperations: popupImmediateTransactionOperations(),
                approvalNetworkResolver: resolve,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                )
            )
            let originalToken = try await materializeToken(controller: controller, snapshot: snapshot)
            let failed = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: originalToken, payload: [:]
            ), profileIdentifier: nil)
            XCTAssertEqual(failed["state"] as? String, "error")
            XCTAssertNotNil(cache.snapshot().entriesByChainId[10])

            for _ in 0..<2 {
                storage.withLock { $0 = .unavailable }
                let disposition = await admission.materialize(handle: snapshot.handle)
                XCTAssertEqual(disposition, .unavailable)
                let retry = try await retryApproval(controller: controller, snapshot: snapshot)
                XCTAssertEqual(retry["state"] as? String, "error")
                XCTAssertEqual(retry["actions"] as? [String], ["retry", "reject"])
                XCTAssertNil(retry["review"])
                let retained = try await store.snapshot(handle: snapshot.handle)
                let response = await store.response(handle: snapshot.handle)
                XCTAssertEqual(retained.phase, .queued)
                XCTAssertNil(response)
            }
            let eventsBeforeRecovery = await store.events()
            XCTAssertEqual(eventsBeforeRecovery, ["claim", "returnToReview"])
            XCTAssertTrue(signingAccess.operations.isEmpty)

            storage.withLock { $0 = .loaded(removed ? .empty : networks) }
            let recovered = try await retryApproval(controller: controller, snapshot: snapshot)
            if removed {
                try await waitForEvent("complete", store: store)
                let error = await store.completedErrorCode(handle: snapshot.handle)
                XCTAssertEqual(error, ProviderResponseError.internalErrorCode)
                let terminal = try await retryApproval(controller: controller, snapshot: snapshot)
                XCTAssertEqual(terminal["state"] as? String, "missing")
            } else {
                XCTAssertEqual(recovered["state"] as? String, "review")
                let review = try XCTUnwrap(recovered["review"] as? [String: Any])
                XCTAssertNotEqual(review["reviewToken"] as? String, originalToken)
                XCTAssertEqual(review["networkName"] as? String, "0xa · \(definition.chainName)")
                let retained = try await store.snapshot(handle: snapshot.handle)
                let response = await store.response(handle: snapshot.handle)
                XCTAssertEqual(retained.phase, .queued)
                XCTAssertNil(response)
            }
            XCTAssertTrue(signingAccess.operations.isEmpty)
        }
    }

    func testAuthenticationCancellationCompletesWithRepairGuidanceWhenNetworkBecomesCorrupt() async throws {
        try await assertInterruptedApprovalCompletesWithRepairGuidance(cancelAuthentication: true)
    }

    func testFeeCorrectionCompletesWithRepairGuidanceWhenNetworkBecomesCorrupt() async throws {
        try await assertInterruptedApprovalCompletesWithRepairGuidance(cancelAuthentication: false)
    }

    private func assertInterruptedApprovalCompletesWithRepairGuidance(cancelAuthentication: Bool) async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 724, provider: .ethereum, method: "signTransaction"
        ), in: store)
        var definition = popupTestNetwork()
        definition.chainId = "0xa"
        let networks = CustomNetworkSnapshot(records: [definition])
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
        let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let resolve: @Sendable (Int) -> ApprovalNetworkResolution = { resolver.approvalResolution(chainId: $0) }
        let processor = requestProcessorForTesting(ethereumNetworkResolver: resolve)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signingAccess = PopupSigningProbe()
        var authentications = 0
        var preflights = 0
        var broadcasts = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                authentications += 1
                if cancelAuthentication {
                    storage.withLock { $0 = .corrupt(recovered: .empty) }
                    return .canceled
                }
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await signingAccess.sign(operation) },
                    retireSigningMaterial: { signingAccess.retireSigningMaterial() }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: .init(
                prepare: popupImmediateTransactionOperations().prepare,
                preflight: { transaction, _ in
                    preflights += 1
                    storage.withLock { $0 = .corrupt(recovered: .empty) }
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    return .walletManagedUpdated(
                        .init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance),
                        popupTransactionEstimate()
                    )
                }
            ),
            invalidateNetworkCache: { cache.invalidate() },
            approvalNetworkResolver: resolve,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor, broadcaster: PopupBroadcastSender { _, _ in
                broadcasts += 1
                return .notSubmitted(.ethereum(.rpc(.notSubmitted)))
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let result = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(result["status"] as? String, "ok")
        XCTAssertNotEqual(result["state"] as? String, "error")
        try await waitForEvent("complete", store: store)
        let response = await store.response(handle: snapshot.handle)
        let error = try XCTUnwrap(response?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        XCTAssertEqual(response?["approvalCommitted"] as? Bool, false)
        XCTAssertNil(response?["result"])
        let terminal = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(terminal["state"] as? String, "missing")
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "complete"])
        XCTAssertEqual(authentications, 1)
        XCTAssertEqual(preflights, cancelAuthentication ? 0 : 1)
        XCTAssertTrue(signingAccess.operations.isEmpty)
        XCTAssertEqual(signingAccess.retirementCount, cancelAuthentication ? 0 : 1)
        XCTAssertEqual(broadcasts, 0)
    }

    func testTransactionNetworkCorruptionDuringApprovalCompletesWithRepairGuidance() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 723, provider: .ethereum, method: "signTransaction"
        ), in: store)
        var definition = popupTestNetwork()
        definition.chainId = "0xa"
        let networks = CustomNetworkSnapshot(records: [definition])
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
        let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let resolve: @Sendable (Int) -> ApprovalNetworkResolution = { resolver.approvalResolution(chainId: $0) }
        let processor = requestProcessorForTesting(ethereumNetworkResolver: resolve)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signingAccess = PopupSigningProbe()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                storage.withLock { $0 = .corrupt(recovered: .empty) }
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await signingAccess.sign(operation) },
                    retireSigningMaterial: { signingAccess.retireSigningMaterial() }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: resolve,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        let response = await store.response(handle: snapshot.handle)
        let error = try XCTUnwrap(response?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        let terminal = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(terminal["state"] as? String, "missing")
        XCTAssertTrue(signingAccess.operations.isEmpty)
    }

    func testReusedTransactionRequestIDAndReplacementAccountDoNotInheritEdits() async throws {
        let store = try makeStore()
        let first = try await enqueue(popupSnapshot(
            id: 723, provider: .ethereum, method: "signTransaction"
        ), in: store)
        var catalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor { _, currentCatalog in
                    let selected = currentCatalog.orderedAccounts[0]
                    return .approval(.approveTransaction(.init(
                        transaction: popupReadyTransaction(),
                        resolvedNetwork: .init(network: popupTransactionNetwork(), source: .custom),
                        walletId: selected.walletId, account: selected.account
                    )))
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: first)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: first.handle.id,
            requestToken: first.handle.requestToken, reviewToken: token,
            payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        let oldApproval = try popupCommand(
            subject: "approveRequest", id: first.handle.id,
            requestToken: first.handle.requestToken, reviewToken: editedToken, payload: [:]
        )
        let cancelled = await controller.dispatchJSON(request: oldApproval, profileIdentifier: nil)
        XCTAssertEqual(cancelled["state"] as? String, "review")
        XCTAssertNotEqual((cancelled["review"] as? [String: Any])?["reviewToken"] as? String, editedToken)

        let original = try XCTUnwrap(first.request)
        guard case .snapshot(let authority) = await store.bridge.configurationSnapshot(
            configurationKey: original.configurationKey, profileIdentifier: nil
        ), case .revoked = await store.bridge.revoke(
            configurationKey: original.configurationKey, provider: .ethereum,
            attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            expected: authority.version, profileIdentifier: nil
        ) else {
            return XCTFail("Expected the original account connection to be revoked")
        }
        let replacement = WalletAccountDescriptor(walletID: "replacement-wallet", account: popupTestAccount())
        catalog = WalletReviewCatalog(accounts: [replacement.specificAccount])
        let next = try await store.enqueue(rawObject: [
            "id": first.handle.id, "name": original.name, "provider": original.provider.rawValue,
            "body": requestBodyForTesting(original), "host": original.host,
            "configurationKey": original.configurationKey,
            "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "workflowVersion": ExtensionBridge.workflowVersion,
        ], approvedAccount: replacement)
        XCTAssertEqual(next.handle.id, first.handle.id)
        XCTAssertNotEqual(next.handle.requestToken, first.handle.requestToken)
        XCTAssertEqual(next.request?.authorizedAccount, replacement)

        let state = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "getApprovalState", id: next.handle.id,
            requestToken: next.handle.requestToken
        ), profileIdentifier: nil)
        let review = try XCTUnwrap(state["review"] as? [String: Any])
        let editor = try XCTUnwrap(review["editor"] as? [String: Any])
        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertEqual(editor["nonce"] as? String, "0")
        XCTAssertEqual(editor["gasPriceGwei"] as? String, "0.00000001")
        let stale = await controller.dispatchJSON(request: oldApproval, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        let unchanged = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: next.handle.id,
            requestToken: next.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual((unchanged["review"] as? [String: Any])?["editor"] as? NSDictionary, editor as NSDictionary)
    }

    func testPreflightFeeNoticeRetainsUpdatedReviewAndRequiresFreshApproval() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 724, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var reviewPreparations = 0
        var preflights = 0
        var sessions = [WalletSigningPreparation]()
        var materials = [PopupSigningProbe]()
        var executedTransactions = [TransactionDraft]()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                let material = PopupSigningProbe()
                let session = makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                )
                materials.append(material)
                sessions.append(session)
                return .unlocked(catalog: catalog, preparation: session)
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    let prepared = popupPreparedTransaction(transaction)
                    source.yieldPreparedFields(prepared)
                    source.ready()
                    return source.stream
                },
                preflight: { transaction, _ in
                    let source = PopupPreflightSource()
                    preflights += 1
                    if preflights == 1 {
                        var updated = transaction
                        updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                        source.resolve(.walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate()))
                    } else {
                        source.resolve(.safe(popupTransactionEstimate()))
                    }
                    return try await source.value(cancellation: nil)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, approval, signer, permit in
                    if let transaction = popupExecutedTransaction(approval: approval) {
                        executedTransactions.append(transaction)
                    }
                    guard let signer, case .success = await signer.sign() else {
                        XCTFail("The fresh approval must use its newly authenticated signer")
                        return .rollback
                    }
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _ in
                    reviewPreparations += 1
                    return .approval(popupTransactionAction())
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )

        let response = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        let review = try XCTUnwrap(response["review"] as? [String: Any])
        let warningToken = try XCTUnwrap(review["reviewToken"] as? String)
        let notice = try XCTUnwrap(review["notice"] as? [String: Any])
        XCTAssertEqual(response["state"] as? String, "review")
        XCTAssertNotEqual(warningToken, token)
        XCTAssertEqual(notice["title"] as? String, Strings.feesUpdated)
        XCTAssertEqual((review["editor"] as? [String: Any])?["gasPriceGwei"] as? String, "0.000000025")
        XCTAssertTrue((response["actions"] as? [String])?.contains("approve") == true)
        XCTAssertTrue(executedTransactions.isEmpty)
        XCTAssertEqual(reviewPreparations, 1)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertFalse(try XCTUnwrap(sessions.first).validateCurrent())
        XCTAssertTrue(try XCTUnwrap(materials.first).operations.isEmpty)
        XCTAssertEqual(materials.first?.retirementCount, 1)

        let stale = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(sessions.count, 1)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: warningToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(preflights, 2)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(executedTransactions.count, 1)
        XCTAssertEqual(executedTransactions.first?.preparedFee, .legacy(gasPrice: 25))
        XCTAssertEqual(materials.map { $0.operations.count }, [0, 1])
        XCTAssertEqual(materials.map(\.retirementCount), [1, 1])
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "claim", "complete"])
    }

    func testAuthenticationCancellationPreservesReviewedFeeNotice() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 725, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var authentications = 0
        var preflights = 0
        let nextNonce = LockedTestValue("0x7")
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                authentications += 1
                guard authentications == 1 else { return .canceled }
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    var prepared = popupPreparedTransaction(transaction)
                    prepared.nonce = nextNonce.value
                    source.yieldPreparedFields(prepared)
                    source.ready()
                    return source.stream
                },
                preflight: { transaction, _ in
                    preflights += 1
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    return .walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate())
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Neither fee correction nor canceled authentication may execute")
                return .rollback
            }) { _ in .approval(popupTransactionAction()) })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let updated = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        let review = try XCTUnwrap(updated["review"] as? [String: Any])
        let correctionToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertNotNil(review["notice"])
        XCTAssertEqual((review["editor"] as? [String: Any])?["nonce"] as? String, "7")
        nextNonce.value = "0x8"

        let canceled = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: correctionToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(canceled["state"] as? String, "review")
        XCTAssertNil(canceled["error"])
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(preflights, 1)

        let fresh = try XCTUnwrap(canceled["review"] as? [String: Any])
        XCTAssertNotEqual(fresh["reviewToken"] as? String, correctionToken)
        XCTAssertEqual(fresh["notice"] as? NSDictionary, review["notice"] as? NSDictionary)
        XCTAssertEqual((fresh["editor"] as? [String: Any])?["nonce"] as? String, "7")
        XCTAssertEqual((fresh["editor"] as? [String: Any])?["gasPriceGwei"] as? String, "0.000000025")
        let stale = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: correctionToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(preflights, 1)
    }
}

import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupTransactionApprovalTests: XCTestCase, PopupTestSupport {
    func testApprovalDispatchAwaitsBroadcastSend() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 32, provider: .ethereum, method: "signTransaction"), in: store)
        let sendGate = makeGate()
        var dispatchCompleted = false
        let sender = PopupBroadcastSender { _, _ in
                    await store.record("sendStarted")
                    await sendGate.wait()
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))

        }
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            await popupPreparedBroadcast(permit: permit, signer: walletAccess)
        }) { request in
            .approval(popupTransactionAction())
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization)) }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                broadcaster: sender)
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )
        let dispatch = Task { @MainActor in
            let response = await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
            dispatchCompleted = true
            return response
        }

        try await waitForEvent("sendStarted", store: store)
        XCTAssertFalse(dispatchCompleted)
        let pendingEvents = await store.events()
        XCTAssertEqual(
            pendingEvents,
            ["claim", "checkpoint", "sendStarted"]
        )

        sendGate.resolve(())
        let response = await dispatch.value
        let events = await store.events()
        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertTrue(dispatchCompleted)
        XCTAssertEqual(
            events,
            ["claim", "checkpoint", "sendStarted", "complete"]
        )
    }

    func testTransactionApprovalAwaitsSynchronousAuthenticationOutputAndPreflight() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 33, provider: .ethereum, method: "signTransaction"), in: store)
        var transaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        let authenticationGate = makeGate()
        var authenticationStarted = false
        var authenticationCount = 0
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var dispatchCompleted = false
        let operations = TransactionApprovalOperations(
            prepare: { incoming, _, _ in
                let source = PopupPreparationSource()
                transaction = popupPreparedTransaction(incoming)
                source.yieldPreparedFields(transaction)
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()
                preflightCompletion = source.resolve
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            let transaction = popupExecutedTransaction(approval: approval)
            XCTAssertNotNil(transaction)
            await store.record("resolve")
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: network,
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    authenticationStarted = true
                    await authenticationGate.wait()
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )
        let dispatch = Task { @MainActor in
            let response = await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
            dispatchCompleted = true
            return response
        }

        try await waitForCondition { authenticationStarted }
        XCTAssertFalse(dispatchCompleted)
        let duplicateApproval = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        XCTAssertEqual(duplicateApproval["status"] as? String, "ignored")
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertFalse(dispatchCompleted)
        authenticationGate.resolve(())
        try await waitForCondition { preflightCompletion != nil }
        XCTAssertFalse(dispatchCompleted)

        preflightCompletion?(.safe(popupTransactionEstimate()))
        let response = await dispatch.value
        let events = await store.events()
        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertTrue(dispatchCompleted)
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(events, ["claim", "resolve", "complete"])
    }

    func testTransactionApprovalRetainsReviewedPayloadAndAppliesExecutionEdits() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 62, provider: .ethereum, method: "signTransaction", transactionGas: "0xc350"), in: store)
        let reviewedTransaction = popupReadyTransaction(gas: "0xc350")
        var approvedTransaction = reviewedTransaction
        approvedTransaction.nonce = "0x7"
        approvedTransaction.gas = "0x6000"
        approvedTransaction.replacePreparedFee(
            .legacy(gasPrice: 25),
            provenance: .init(gasPrice: .manual)
        )
        let network = popupTransactionNetwork()
        var preparations = 0
        var executionCount = 0
        let backingAccess = PopupSigningProbe()
        let operations = TransactionApprovalOperations(
            prepare: { transaction, forceGasCheck, _ in
                let source = PopupPreparationSource()
                var prepared = popupPreparedTransaction(transaction)
                if forceGasCheck { prepared.gas = approvedTransaction.gas }
                source.yieldPreparedFields(prepared)
                source.ready()
                return source.stream
            },
            preflight: { canonical, _ in
                let source = PopupPreflightSource()
                XCTAssertEqual(canonical.nonce.flatMap { UInt(hexString: $0) }, 7)
                XCTAssertEqual(canonical.gas, approvedTransaction.gas)
                XCTAssertEqual(canonical.preparedFee, approvedTransaction.preparedFee)
                XCTAssertEqual(canonical.feeProvenance, approvedTransaction.feeProvenance)
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            executionCount += 1
            guard case .signing(_, .ethereumTransaction(let checked, _)) = approval.kind else {
                XCTFail("Expected the reviewed transaction")
                return approvedFailureForTesting(.internalError, permit: permit)
            }
            let transaction = checked.transaction
            XCTAssertEqual(transaction.from, reviewedTransaction.from)
            XCTAssertEqual(transaction.to, reviewedTransaction.to)
            XCTAssertEqual(transaction.value, reviewedTransaction.value)
            XCTAssertEqual(transaction.data, reviewedTransaction.data)
            XCTAssertEqual(transaction.nonce, approvedTransaction.nonce)
            XCTAssertEqual(transaction.gas, approvedTransaction.gas)
            XCTAssertEqual(
                transaction.preparedFee,
                approvedTransaction.preparedFee
            )
            XCTAssertEqual(
                transaction.feeProvenance,
                approvedTransaction.feeProvenance
            )
            guard let walletAccess,
                  case .success = await walletAccess.sign(),
                  let operation = backingAccess.operations.first,
                  case .ethereumTransaction(let bound, let boundNetwork) = operation.payload else {
                XCTFail("Expected a signer bound to the final transaction")
                return .rollback
            }
            XCTAssertEqual(bound.review, checked.review)
            XCTAssertEqual(bound.deadline, checked.deadline)
            let boundTransaction = bound.transaction
            XCTAssertEqual(operation.approvedAccount, popupTestAccountDescriptor())
            XCTAssertEqual(operation.handle, snapshot.handle)
            XCTAssertEqual(boundTransaction.nonce, approvedTransaction.nonce)
            XCTAssertEqual(boundTransaction.gas, approvedTransaction.gas)
            XCTAssertEqual(boundTransaction.preparedFee, approvedTransaction.preparedFee)
            XCTAssertEqual(boundTransaction.feeProvenance, approvedTransaction.feeProvenance)
            XCTAssertEqual(boundTransaction.from, reviewedTransaction.from)
            XCTAssertEqual(boundTransaction.to, reviewedTransaction.to)
            XCTAssertEqual(boundTransaction.value, reviewedTransaction.value)
            XCTAssertEqual(boundTransaction.data, reviewedTransaction.data)
            XCTAssertEqual(boundNetwork.network, network)
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            preparations += 1
            return .approval(.approveTransaction(SendTransactionAction(
                transaction: reviewedTransaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: network,
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await backingAccess.sign(operation) },
                    retireSigningMaterial: { backingAccess.retireSigningMaterial() }
                )) }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let initialToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: initialToken,
            payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        let editedReview = try XCTUnwrap(edited["review"] as? [String: Any])
        let editor = try XCTUnwrap(editedReview["editor"] as? [String: Any])
        XCTAssertEqual(editor["nonce"] as? String, "7")
        XCTAssertEqual(editor["gasPriceGwei"] as? String, "0.000000025")
        let token = try XCTUnwrap(editedReview["reviewToken"] as? String)
        XCTAssertNotEqual(token, initialToken)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )

        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )

        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(executionCount, 1)
        XCTAssertEqual(backingAccess.operations.count, 1)
        XCTAssertEqual(backingAccess.retirementCount, 1)
    }

    func testTransactionApprovalPreservesReviewedPayloadAfterPreflightEndpointMismatch() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 63, provider: .ethereum, method: "signTransaction"), in: store)
        let reviewedTransaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        var preparations = 0
        var authenticationCount = 0
        var resolveCount = 0
        let mismatchedEndpoint = LockedTestValue(true)
        let signing = PopupSigningProbe()
        let operations = TransactionApprovalOperations(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                let prepared = popupPreparedTransaction(transaction)
                if !mismatchedEndpoint.value { source.estimate(popupTransactionEstimate()) }
                source.yieldPreparedFields(prepared)
                source.ready()
                return source.stream
            },
            preflight: { canonical, _ in
                let source = PopupPreflightSource()
                let estimate = mismatchedEndpoint.value
                    ? GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 99)
                    : popupTransactionEstimate()
                source.resolve(.safe(estimate))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            let transaction = popupExecutedTransaction(approval: approval)
            XCTAssertEqual(transaction?.from, reviewedTransaction.from)
            XCTAssertEqual(transaction?.to, reviewedTransaction.to)
            XCTAssertEqual(transaction?.value, reviewedTransaction.value)
            XCTAssertEqual(transaction?.data, reviewedTransaction.data)
            guard let walletAccess, case .success = await walletAccess.sign(),
                  let operation = signing.operations.last,
                  case .ethereumTransaction(let checked, _) = operation.payload else {
                XCTFail("Healthy retry must sign the original reviewed payload")
                return .rollback
            }
            let signed = checked.transaction
            XCTAssertEqual(signed.from, reviewedTransaction.from)
            XCTAssertEqual(signed.to, reviewedTransaction.to)
            XCTAssertEqual(signed.value, reviewedTransaction.value)
            XCTAssertEqual(signed.data, reviewedTransaction.data)
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            preparations += 1
            return .approval(.approveTransaction(SendTransactionAction(
                transaction: reviewedTransaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: network,
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await signing.sign(operation) },
                        retireSigningMaterial: { signing.retireSigningMaterial() }
                    ))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(
            controller: controller,
            snapshot: snapshot
        )
        let beforeApproval = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        let displayedReview = try XCTUnwrap(beforeApproval["review"] as? [String: Any])
        XCTAssertEqual(displayedReview["destination"] as? String, reviewedTransaction.to)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )

        let rejectedPreflight = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(rejectedPreflight["state"] as? String, "review")
        let review = try XCTUnwrap(rejectedPreflight["review"] as? [String: Any])
        let retryToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertNotEqual(retryToken, token)
        let actions = try XCTUnwrap(rejectedPreflight["actions"] as? [String])
        XCTAssertTrue(actions.contains("retryTransaction"))
        XCTAssertFalse(actions.contains("approve"))
        XCTAssertNotNil(review["notice"])
        let displayedFields: Set<String> = ["account", "networkName", "destination", "valueLine", "feeLines", "dataInterpretation", "editor"]
        XCTAssertEqual(review.filter { displayedFields.contains($0.key) } as NSDictionary,
            displayedReview.filter { displayedFields.contains($0.key) } as NSDictionary)
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(resolveCount, 0)
        XCTAssertTrue(signing.operations.isEmpty)
        XCTAssertEqual(signing.retirementCount, 1)
        let abandoned = await store.events()
        XCTAssertEqual(abandoned, ["claim", "abandon"])
        let stale = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authenticationCount, 1)

        mismatchedEndpoint.value = false
        let retry = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "retryTransaction", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: retryToken
        ), profileIdentifier: nil)
        let freshToken = try XCTUnwrap((retry["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(resolveCount, 0)
        XCTAssertTrue(signing.operations.isEmpty)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: freshToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(authenticationCount, 2)
        XCTAssertEqual(resolveCount, 1)
        XCTAssertEqual(signing.operations.count, 1)
        XCTAssertEqual(signing.retirementCount, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "claim", "complete"])
    }

    func testTransactionApprovalRejectsFreshRPCEndpointDrift() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 64, provider: .ethereum, method: "signTransaction"), in: store)
        let transaction = popupReadyTransaction()
        let reviewedNetwork = popupTransactionNetwork()
        let changedNetwork = EthereumNetwork(
            chainId: reviewedNetwork.chainId,
            name: reviewedNetwork.name,
            symbol: reviewedNetwork.symbol,
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(
                URL(string: "https://other-rpc.example")!
            ),
            isTestnet: reviewedNetwork.isTestnet,
            mightShowPrice: reviewedNetwork.mightShowPrice,
            explorer: reviewedNetwork.explorer
        )
        var currentNetwork = ResolvedEthereumNetwork(network: reviewedNetwork, source: .custom)
        var preparations = 0
        var resolveCount = 0
        let operations = TransactionApprovalOperations(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                let prepared = popupPreparedTransaction(transaction)
                source.yieldPreparedFields(prepared)
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            preparations += 1
            return .approval(.approveTransaction(SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: .init(network: reviewedNetwork, source: .custom),
                walletId: "wallet",
                account: popupTestAccount()
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    currentNetwork = .init(network: changedNetwork, source: .custom)
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: { chainID in
                chainID == currentNetwork.network.chainId ? .resolved(currentNetwork) : .missing
            },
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
            payload: [:]
        )

        let response = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["state"] as? String, "missing")
        XCTAssertNil(response["review"])
        let error = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
        XCTAssertEqual(error, 4100)
        XCTAssertFalse(committed)
        let retry = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(retry["state"] as? String, "missing")
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(resolveCount, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete"])
    }
}

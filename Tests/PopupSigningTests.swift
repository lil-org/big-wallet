import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupSigningTests: XCTestCase, PopupTestSupport {
    func testMessageApprovalRetainsReviewedActionAndUsesFreshUnlockedAccess() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 60, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let unlockedCatalog = WalletReviewCatalog(
            accounts: catalog.orderedAccounts,
            identity: catalog.identity
        )
        var preparations = 0
        var catalogReads = 0
        var executions = 0
        var events = [String]()
        let authenticationGate = makeGate()
        var authenticationStarted = false
        var authenticatedAccess: WalletSigningPreparation?
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            executions += 1
            events.append("execute")
            XCTAssertNotNil(walletAccess)
            XCTAssertFalse(authenticatedAccess?.validateCurrent() == true)
            XCTAssertEqual(authenticatedAccess?.approvedAccount, popupTestAccountDescriptor())
            guard case .signing(_, .signature(.ethereumPersonalMessage(let payload))) = approval.kind else {
                XCTFail("Expected the reviewed message")
                return approvedFailureForTesting(.internalError, permit: permit)
            }
            XCTAssertEqual(payload, Data("reviewed".utf8))
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _, access in
            preparations += 1
            events.append("prepare")
            XCTAssertEqual(access.identity, catalog.identity)
            XCTAssertEqual(access.orderedAccounts, catalog.orderedAccounts)
            return .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: popupTestAccount(),
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: {
                    catalogReads += 1
                    return catalog
                },
                unlockWallets: { _, authorization in
                    XCTAssertEqual(authorization.approvedAccount, popupTestAccountDescriptor())
                    events.append("authenticate")
                    authenticationStarted = true
                    await authenticationGate.wait()
                    let access = makeWalletSigningPreparationForTesting(scope: authorization)
                    authenticatedAccess = access
                    return .unlocked(catalog: unlockedCatalog, preparation: access)
                }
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
            payload: [:]
        )

        let dispatch = Task { @MainActor in
            await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
        }

        try await waitForCondition { authenticationStarted }
        XCTAssertEqual(preparations, 1)
        let readsBeforeAuthentication = catalogReads
        authenticationGate.resolve(())
        let response = await dispatch.value

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(preparations, 1)
        XCTAssertGreaterThan(catalogReads, readsBeforeAuthentication)
        XCTAssertEqual(executions, 1)
        XCTAssertEqual(events, ["prepare", "authenticate", "execute"])
    }

    func testPopupRejectsSignerBoundToAnotherReviewedCatalogAccount() async throws {
        for transactionApproval in [false, true] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 810, provider: .ethereum, method: transactionApproval ? "signTransaction" : "signPersonalMessage"), in: store)
            let account = popupTestAccount()
            let approvedAccount = popupTestAccountDescriptor()
            let otherAccount = WalletAccountDescriptor(walletID: "other-wallet", account: account)
            let catalog = WalletReviewCatalog(accounts: [
                SpecificWalletAccount(walletId: approvedAccount.walletID, account: account),
                SpecificWalletAccount(walletId: otherAccount.walletID, account: account),
            ])
            var returnedSigner: WalletSigningPreparation!
            let transaction = popupReadyTransaction()
            let action: DappRequestAction = transactionApproval
                ? .approveTransaction(SendTransactionAction(
                    transaction: transaction,
                    resolvedNetwork: .init(network: popupTransactionNetwork(), source: .custom),
                    walletId: approvedAccount.walletID,
                    account: account
                ))
                : .approveMessage(SignMessageAction(
                    subject: .signPersonalMessage,
                    walletId: approvedAccount.walletID,
                    account: account,
                    meta: "reviewed",
                    payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                ))
            var preparations = 0
            var executions = 0
            let processor = CompactPopupProcessor(execute: { request, _, _, permit in
                executions += 1
                return approvedFailureForTesting(.internalError, permit: permit)
            }) { _ in
                preparations += 1
                return .approval(action)
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { catalog },
                    unlockWallets: { _, authorization in
                        returnedSigner = makeWalletSigningPreparationForTesting(scope: walletSigningScopeForTesting(approvedAccount: otherAccount, handle: authorization.handle, deadline: authorization.signingDeadline))
                        XCTAssertEqual(authorization.approvedAccount, approvedAccount)
                        return .unlocked(catalog: catalog, preparation: returnedSigner)
                    }
                ),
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
                        XCTFail("A mismatched signer must not reach transaction preflight")
                        source.resolve(.unavailable(popupTransactionEstimate()))
                        return try await source.value(cancellation: nil)
                    }
                ),
                approvalNetworkResolver: popupApprovalNetwork,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let response = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: [:]
            ), profileIdentifier: nil)

            XCTAssertEqual(preparations, 1)
            XCTAssertEqual(response["state"] as? String, "error")
            XCTAssertNil(response["review"])
            let retry = try await retryApproval(controller: controller, snapshot: snapshot)
            XCTAssertEqual(retry["state"] as? String, "review")
            XCTAssertNotEqual((retry["review"] as? [String: Any])?["reviewToken"] as? String, token)
            XCTAssertEqual(preparations, 2)
            XCTAssertEqual(executions, 0)
            XCTAssertFalse(returnedSigner.validateCurrent())
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
        }
    }

    func testPopupSignerSignsOnlyReviewedAccountAndPayloadOnce() async throws {
        let accounts = [popupTestAccount(), WalletAccount(
            address: "0x0000000000000000000000000000000000000002",
            coin: .ethereum, derivation: .custom,
            derivationPath: "m/44'/60'/0'/0/1", publicKey: "", extendedPublicKey: ""
        )]
        let catalog = WalletReviewCatalog(accounts: accounts.map {
            SpecificWalletAccount(walletId: "wallet", account: $0)
        })
        let backingAccess = PopupSigningProbe()
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 811, provider: .ethereum, method: "signPersonalMessage"), in: store)
        var executions = 0
        var reviewCatalogReads = 0
        var approvalCatalogReads = 0
        var labelRefreshes = 0
        let processor = CompactPopupProcessor(execute: { request, _, signer, permit in
            executions += 1
            guard let signer,
                  case .success(.response) = await signer.sign(),
                  case .failure(.authorizationUnavailable) = await signer.sign() else {
                XCTFail("Only the first approved signing attempt may succeed")
                return .rollback
            }
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage, walletId: "wallet", account: accounts[0],
                meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: {
                    reviewCatalogReads += 1
                    return catalog
                },
                approvalCatalog: {
                    approvalCatalogReads += 1
                    return catalog
                },
                unlockWallets: { _, authorization in
                    .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await backingAccess.sign(operation) },
                        retireSigningMaterial: { backingAccess.retireSigningMaterial() }
                    ))
                },
                refreshAccountNames: {
                    labelRefreshes += 1
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let refreshesBeforeSigning = labelRefreshes
        XCTAssertGreaterThan(reviewCatalogReads, 0)
        XCTAssertGreaterThan(refreshesBeforeSigning, 0)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: [:]
        ), profileIdentifier: nil)

        XCTAssertEqual(executions, 1)
        XCTAssertGreaterThanOrEqual(approvalCatalogReads, 2)
        XCTAssertEqual(labelRefreshes, reviewCatalogReads)
        XCTAssertEqual(backingAccess.operations.count, 1)
        let operation = try XCTUnwrap(backingAccess.operations.first)
        XCTAssertEqual(operation.approvedAccount, WalletAccountDescriptor(walletID: "wallet", account: accounts[0]))
        XCTAssertEqual(operation.handle, snapshot.handle)
        guard case .signature(.ethereumPersonalMessage(let message)) = operation.payload else {
            return XCTFail("Expected the reviewed personal-sign payload")
        }
        XCTAssertEqual(message, Data("reviewed".utf8))
    }

    func testMessageApprovalPersistsDenialWhenAccountDisappears() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 61, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let emptyCatalog = WalletReviewCatalog(accounts: [], identity: catalog.identity)
        var preparations = 0
        var authenticationCount = 0
        var staleResolveCount = 0
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            staleResolveCount += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            preparations += 1
            return .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: popupTestAccount(),
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    return .unlocked(catalog: emptyCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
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
            payload: [:]
        )

        let response = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )

        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(response["status"] as? String, "ok")
        let error = await store.completedErrorCode(handle: snapshot.handle)
        let committed = await store.completedApprovalWasCommitted(handle: snapshot.handle)
        XCTAssertEqual(error, ProviderResponseError.internalErrorCode)
        XCTAssertFalse(committed)
        let retry = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(retry["state"] as? String, "missing")
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(staleResolveCount, 0)
        let storeEvents = await store.events()
        XCTAssertEqual(storeEvents, ["claim", "complete"])
    }

    func testApprovalDispatchAwaitsAuthenticationAndFinalPersistence() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 30, provider: .ethereum, method: "signPersonalMessage"), in: store)
        await store.suspendNextCompletion()
        let authenticationGate = makeGate()
        var authenticationStarted = false
        var dispatchCompleted = false
        let processor = CompactPopupProcessor { request in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: popupTestAccount(),
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authenticationStarted = true
                    await authenticationGate.wait()
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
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
        let authenticationEvents = await store.events()
        XCTAssertEqual(authenticationEvents, ["claim"])

        authenticationGate.resolve(())
        try await waitForEvent("completeStarted", store: store)
        XCTAssertFalse(dispatchCompleted)

        await store.resumeCompletion()
        let response = await dispatch.value
        let completionEvents = await store.events()
        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertTrue(dispatchCompleted)
        XCTAssertEqual(
            completionEvents,
            ["claim", "completeStarted", "complete"]
        )
    }

    func testExecutingApprovalIgnoresPopupRetryAndStaleActions() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 31, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let executionGate = makeGate()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var authenticationCount = 0
        var executionCount = 0
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            executionCount += 1
            await executionGate.wait()
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { request in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: popupTestAccount(),
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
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
            await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        }

        try await waitForCondition { executionCount == 1 }
        let pending = try popupCommand(subject: "getPendingRequests", id: 99)
        let queue = await controller.dispatchJSON(request: pending, profileIdentifier: nil)
        let current = try XCTUnwrap(queue["currentRequest"] as? [String: Any])
        XCTAssertEqual(queue["pendingCount"] as? Int, 1)
        XCTAssertEqual(current["requestToken"] as? String, snapshot.handle.requestToken)
        for subject in ["getApprovalState", "retryApproval"] {
            let command = try popupCommand(
                subject: subject,
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let response = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            XCTAssertEqual(response["state"] as? String, "working")
            XCTAssertEqual(response["actions"] as? [String], [])
            XCTAssertNil(response["review"])
        }
        let repeated = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        let reject = try popupCommand(
            subject: "rejectRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let rejected = await controller.dispatchJSON(request: reject, profileIdentifier: nil)
        XCTAssertEqual(repeated["status"] as? String, "ignored")
        XCTAssertEqual(rejected["status"] as? String, "ignored")
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(executionCount, 1)
        let pendingEvents = await store.events()
        XCTAssertEqual(pendingEvents, ["claim"])

        executionGate.resolve(())
        let response = await dispatch.value
        let events = await store.events()
        let approvalWasCommitted = await store.completedApprovalWasCommitted(handle: snapshot.handle)
        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(events, ["claim", "complete"])
        XCTAssertTrue(approvalWasCommitted)
        XCTAssertEqual(executionCount, 1)
    }

    func testBroadcastCheckpointsBeforeSendAndCompletion() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 7, provider: .ethereum, method: "signTransaction"), in: store)
        let expectedNetwork = ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom)
        let sender = PopupBroadcastSender { _, network in
            XCTAssertEqual(network, expectedNetwork)
            XCTAssertEqual(network.rpcURL, expectedNetwork.rpcURL)
            XCTAssertEqual(network.allowsAlchemyAuthorization, expectedNetwork.allowsAlchemyAuthorization)
            await store.record("send")
            return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
        }
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            XCTAssertTrue(permit.isExecuting)
            return await popupPreparedBroadcast(permit: permit, signer: walletAccess)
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
            id: 7,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let broadcastEvents = await store.events()
        XCTAssertEqual(
            broadcastEvents,
            ["claim", "checkpoint", "send", "complete"]
        )
    }

    func testConsumedSignerCanAcquireLeaseAndIsInvalidatedBeforeBroadcastSend() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 411, provider: .ethereum, method: "signTransaction"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let owned = PopupSigningProbe()
        let leaseState = CompactExecutionLeaseState(held: false)
        var access: WalletSigningPreparation!
        var boundSigner: (any WalletSigning)?
        await store.setBroadcastCheckpointHook {
            XCTAssertFalse(leaseState.isReleased)
            XCTAssertEqual(owned.retirementCount, 1)
        }
        let sender = PopupBroadcastSender { _, _ in
                    XCTAssertFalse(access.validateCurrent())
                    XCTAssertTrue(leaseState.isReleased)
                    XCTAssertEqual(owned.retirementCount, 1)
                    guard let boundSigner,
                          case .failure(.authorizationUnavailable) = await boundSigner.sign() else {
                        XCTFail("Broadcast must not retain signing authority")
                        return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))
                    }
                    await store.record("send")
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))

        }
        let processor = CompactPopupAccessProcessor(execute: { request, _, signer, permit in
            guard let signer,
                  case .success(.broadcast(let signed)) = await signer.sign() else {
                XCTFail("Expected approved signing before acquiring a lease")
                return .rollback
            }
            boundSigner = signer
            XCTAssertFalse(access.validateCurrent())
            XCTAssertTrue(leaseState.isReleased)
            await store.record("signed")
            return .broadcast(signed)
        }) { _, _ in
            .approval(popupTransactionAction())
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    access = makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await owned.sign(operation) },
                        retireSigningMaterial: { owned.retireSigningMaterial() },
                        commit: .vault(acquire: {
                            XCTAssertEqual(owned.operations.count, 1)
                            leaseState.acquire()
                            await store.record("lease")
                            return WalletExecutionLease { leaseState.release() }
                        })
                    )
                    return .unlocked(catalog: catalog, preparation: access)
                }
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

        _ = await controller.dispatchJSON(request: approve, profileIdentifier: nil)

        let events = await store.events()
        XCTAssertEqual(events, ["claim", "signed", "lease", "checkpoint", "send", "complete"])
        XCTAssertEqual(owned.operations.count, 1)
    }

    func testVaultRotationDuringSigningDiscardsPreparedBroadcast()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 415, provider: .ethereum, method: "signTransaction"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let accessIsCurrent = LockedTestValue(true)
        var rotateDuringSigning = true
        let sender = PopupBroadcastSender { _, _ in
                    await store.record("broadcastSent")
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))

        }
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            let broadcast = await popupPreparedBroadcast(permit: permit, signer: walletAccess)
            if rotateDuringSigning {
                accessIsCurrent.value = false
            }
            return broadcast
        }) { request, _ in
            .approval(popupTransactionAction())
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization, isCurrent: {
                        accessIsCurrent.value
                    }))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                broadcaster: sender)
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

        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let events = await store.events()

        XCTAssertEqual(events, ["claim", "abandon"])

        accessIsCurrent.value = true
        rotateDuringSigning = false
        _ = try await retryApproval(controller: controller, snapshot: snapshot)
        let retryToken = try await materializeToken(
            controller: controller,
            snapshot: snapshot
        )
        let retry = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: retryToken,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: retry,
            profileIdentifier: nil
        )

        let retryEvents = await store.events()
        XCTAssertEqual(retryEvents, [
            "claim", "abandon",
            "claim", "checkpoint", "broadcastSent", "complete",
        ])
    }

    func testNativeAuthorityChangeDuringAuthenticationReleasesWithoutSigning()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 419,
            provider: .ethereum,
            method: "signPersonalMessage", revisions: popupRevisions(ethereum: 3, solana: 2)), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let authenticationGate = makeGate()
        var authenticationStarted = false
        var resolveCount = 0
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
            return approvedFailureForTesting(.internalError, permit: permit)
        }) { request, _ in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: account,
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    authenticationStarted = true
                    await authenticationGate.wait()
                    return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                clock: { now }
            )
        )
        let token = try await materializeToken(
            controller: controller,
            snapshot: snapshot
        )
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let approval = Task { @MainActor in
            await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
        }

        try await waitForCondition { authenticationStarted }
        await store.setAuthorityCurrent(false)
        authenticationGate.resolve(())
        _ = await approval.value

        XCTAssertEqual(resolveCount, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testVaultAuthenticationCancellationCreatesFreshReviewAuthority()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 412, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            XCTFail("Cancellation must not sign")
            return approvedFailureForTesting(.internalError, permit: permit)
        }) { request, _ in
            .approval(.approveMessage(SignMessageAction(
                subject: .signPersonalMessage,
                walletId: "wallet",
                account: account,
                meta: "reviewed",
                payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
            )))
        }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, _ in .canceled }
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
            payload: [:]
        )

        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let state = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )
        let events = await store.events()

        XCTAssertEqual(events, ["claim", "abandon"])
        XCTAssertEqual(state["state"] as? String, "review")
        let freshToken = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertNotEqual(freshToken, token)
        XCTAssertEqual(state["actions"] as? [String], ["approve", "reject"])
        XCTAssertNil(state["error"])
        XCTAssertNil(state["secureSetupRequired"])
        let stale = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual((stale["review"] as? [String: Any])?["reviewToken"] as? String, freshToken)
        let retainedEvents = await store.events()
        XCTAssertEqual(retainedEvents, events)
    }
}

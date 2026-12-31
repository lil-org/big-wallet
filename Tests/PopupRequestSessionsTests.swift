import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
// ∅ 2026 lil org

import Foundation
import Darwin
import Synchronization
import XCTest
@testable import Big_Wallet

private func popupNativeDeliveryOwner(runtime: UUID = UUID()) -> NativeDeliveryOwner {
    NativeDeliveryOwner(
        runtimeInstanceIdentifier: runtime,
        processIdentifier: 42,
        processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
        bundleURL: URL(fileURLWithPath: "/tmp/Big Wallet.app"),
        marketingVersion: "1.0.99",
        buildVersion: "148"
    )!
}

private let popupRequestAdmissionDeadline = 2_000_000_900_000

private enum PopupRequestSessionsTestError: Error {
    case timedOut
    case expectedApprovedTransaction
}

private final class PopupPreparationSource: Sendable {
    let stream: AsyncThrowingStream<TransactionPreparationEvent, Error>
    private let continuation: AsyncThrowingStream<TransactionPreparationEvent, Error>.Continuation

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
    func yield(_ event: TransactionPreparationEvent) { continuation.yield(event) }
    func yieldPreparedFields(_ transaction: TransactionDraft) {
        yieldPreparedFields(transaction, includingNonce: true)
    }
    func yieldPreparedFields(_ transaction: TransactionDraft, includingNonce: Bool) {
        if includingNonce, let nonce = transaction.nonce { yield(.nonce(nonce)) }
        if let gas = transaction.gas { yield(.gasLimit(gas)) }
        if let fee = transaction.preparedFee {
            yield(.resolvedFee(.init(preparedFee: fee, provenance: transaction.feeProvenance)))
        }
        if let interpretation = transaction.interpretation { yield(.interpretation(interpretation)) }
    }
    func estimate(_ estimate: GasEstimate) { yield(.feeEstimate(estimate)) }
    func ready() { yield(.ready) }
    func fail(_ error: TransactionPreparationFailure) { continuation.finish(throwing: error) }

}

private final class PopupCancellationRecorder: Sendable {
    private let cancelled = Mutex(false)
    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
}

private final class PopupPreflightSource: Sendable {
    private let result = TestDeferred<TransactionFeePreflightResult>()

    func resolve(_ value: TransactionFeePreflightResult) { result.resolve(.success(value)) }

    func value(cancellation: PopupCancellationRecorder? = nil) async throws -> TransactionFeePreflightResult {
        try await withTaskCancellationHandler {
            try await result.value()
        } onCancel: {
            cancellation?.cancel()
        }
    }
}

func unusedPopupTransactionOperations() -> TransactionApprovalOperations {
    TransactionApprovalOperations(
        prepare: { _, _, _ in
            let source = PopupPreparationSource()
            XCTFail("A nontransaction review must not prepare a transaction")
            return source.stream
        },
        preflight: { _, _ in
            let source = PopupPreflightSource()
            XCTFail("A nontransaction review must not preflight a transaction")
            return try await source.value(cancellation: nil)
        }
    )
}

@MainActor
final class PopupRequestSessionsTests: XCTestCase {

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

    func testReservedRejectionAndQueueRepliesNeverPrepareAReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 700, provider: .ethereum, method: "signTransaction"), in: store)
        var catalogReads = 0
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                catalogReads += 1
                return WalletReviewCatalog(account: popupTestAccount())
            }, unlockWallets: { _, _ in
                XCTFail("Reserved replies must not authenticate")
                return .canceled
            }),
            loadsTransactionContext: false,
            transactionApprovalOperations: unusedPopupTransactionOperations(),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(popupTransactionAction())
            })
        )
        let queue = await controller.dispatchJSON(
            request: try popupCommand(subject: "getPendingRequests", id: 699), profileIdentifier: nil
        )
        XCTAssertEqual(queue["pendingCount"] as? Int, 1)
        await store.forceNextRejectResult(.ownershipLost)
        let reply = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(reply["status"] as? String, "ignored")
        XCTAssertEqual(reply["state"] as? String, "working")
        XCTAssertEqual(catalogReads, 0)
        XCTAssertEqual(preparations, 0)
    }

    func testCommandRepliesCarryCurrentStateWithoutAnotherRead() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 701, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let stale = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased(),
            payload: [:]
        )
        let ignored = popupResponseJSON(await controller.dispatch(request: stale, profileIdentifier: nil))
        XCTAssertEqual(Set(ignored.keys), ["status", "approval"])
        XCTAssertEqual(ignored["status"] as? String, "ignored")
        let current = try XCTUnwrap(ignored["approval"] as? [String: Any])
        XCTAssertEqual(current["state"] as? String, "review")
        XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, token)
        let reject = try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let completed = popupResponseJSON(await controller.dispatch(request: reject, profileIdentifier: nil))
        XCTAssertEqual(completed["status"] as? String, "ok")
        XCTAssertEqual((completed["approval"] as? [String: Any])?["state"] as? String, "missing")
        let pending = await controller.dispatchJSON(
            request: try popupCommand(subject: "getPendingRequests", id: 702),
            profileIdentifier: nil
        )
        XCTAssertEqual((pending["completedResponses"] as? [[String: Any]])?.count, 1)
    }

    func testTransactionResponsesOwnLoadingPresentationAndTransientEditFeedback() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 705, provider: .ethereum, method: "signTransaction"), in: store)
        let transaction = popupReadyTransaction()
        let action = SendTransactionAction(
            transaction: transaction,
            resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
            walletId: "wallet", account: popupTestAccount()
        )
        var finishPreparation: (() -> Void)?
        var preparationInput: TransactionDraft?
        var preparationUpdate: ((TransactionDraft) -> Void)?
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    let source = PopupPreparationSource()
                    preparationInput = incoming
                    preparationUpdate = source.yieldPreparedFields
                    finishPreparation = source.ready
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()

                    return try await source.value(cancellation: nil)
                }
            ),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in .approval(.approveTransaction(action)) }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let preparing = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        let preparingReview = try XCTUnwrap(preparing["review"] as? [String: Any])
        XCTAssertNil(preparingReview["phase"])
        XCTAssertEqual(preparingReview["canBackOffRefresh"] as? Bool, false)
        XCTAssertEqual((preparingReview["feeLines"] as? [String])?.last, Strings.calculating.withEllipsis)

        let complete = try XCTUnwrap(finishPreparation)
        let prepared = popupPreparedTransaction(try XCTUnwrap(preparationInput))
        preparationUpdate?(prepared)
        complete()
        let ready = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let readyReview = try XCTUnwrap(ready["review"] as? [String: Any])
        XCTAssertNil(readyReview["phase"])
        XCTAssertEqual(readyReview["canBackOffRefresh"] as? Bool, true)
        XCTAssertFalse((readyReview["feeLines"] as? [String] ?? []).contains(Strings.calculating.withEllipsis))
        let token = try XCTUnwrap(readyReview["reviewToken"] as? String)
        let edits = try popupCommand(
            subject: "applyTransactionEdits", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token,
            payload: ["mode": "custom", "nonce": "1", "gasPriceGwei": "invalid"]
        )
        let invalid = popupResponseJSON(await controller.dispatch(request: edits, profileIdentifier: nil))
        XCTAssertEqual(Set(invalid.keys), ["status", "approval", "editsError"])
        XCTAssertEqual(invalid["status"] as? String, "ok")
        XCTAssertEqual(invalid["editsError"] as? Bool, true)
        let unchanged = try XCTUnwrap(invalid["approval"] as? [String: Any])
        XCTAssertNil(unchanged["editsError"])
        XCTAssertEqual(unchanged as NSDictionary, ready.json.filter { $0.key != "status" } as NSDictionary)
        let refreshed = popupResponseJSON(await controller.dispatch(request: read, profileIdentifier: nil))
        XCTAssertEqual(Set(refreshed.keys), ["status", "approval"])
        XCTAssertEqual(refreshed["approval"] as? NSDictionary, unchanged as NSDictionary)
    }

    func testTransactionTokenRotationDuringCatalogReadReturnsCurrentReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 709, provider: .ethereum, method: "signTransaction"), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let action = SendTransactionAction(
            transaction: popupReadyTransaction(),
            resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
            walletId: "wallet", account: popupTestAccount()
        )
        let source = PopupPreparationSource()
        var preparationInput: TransactionDraft?
        var preparations = 0
        let catalogStarted = expectation(description: "Cached catalog read started")
        let catalogGate = makeGate()
        defer { catalogGate.resolve(()) }
        var suspendCatalog = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if suspendCatalog {
                    suspendCatalog = false
                    catalogStarted.fulfill()
                    await catalogGate.wait()
                }
                return catalog
            }),
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    preparationInput = incoming
                    return source.stream
                },
                preflight: { transaction, _ in
                    XCTFail("A stale approval must not preflight")
                    return .unavailable(.init(info: nil, nextBaseFee: nil))
                }
            ),
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(.approveTransaction(action))
            })
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken)
        let initial = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        let initialToken = try XCTUnwrap((initial["review"] as? [String: Any])?["reviewToken"] as? String)
        suspendCatalog = true
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        defer { pending.cancel() }
        await fulfillment(of: [catalogStarted], timeout: 2)

        let prepared = popupPreparedTransaction(try XCTUnwrap(preparationInput))
        source.yieldPreparedFields(prepared)
        source.ready()
        let updated = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let updatedToken = try XCTUnwrap((updated["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertNotEqual(updatedToken, initialToken)
        catalogGate.resolve(())

        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "review")
        XCTAssertEqual((completed["review"] as? [String: Any])?["reviewToken"] as? String, updatedToken)
        XCTAssertEqual((completed["review"] as? [String: Any])?["canBackOffRefresh"] as? Bool, true)
        XCTAssertEqual(preparations, 1)
        let staleApproval = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: initialToken, payload: [:])
        let ignored = await controller.dispatchJSON(request: staleApproval, profileIdentifier: nil)
        XCTAssertEqual(ignored["status"] as? String, "ignored")
        XCTAssertEqual((ignored["review"] as? [String: Any])?["reviewToken"] as? String, updatedToken)
    }

    func testRejectedRequestCannotReappearAfterSuspendedPreparation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 706, provider: .ethereum), in: store)
        let started = expectation(description: "Preparation started")
        let gate = makeGate()
        let processor = PreparationRecordingDappRequestProcessor()
        processor.beforePreparation = {
            started.fulfill()
            await gate.wait()
        }
        let controller = makePopupSessionsForTesting(
            store: store, walletEnvironment: popupWalletEnvironment(), loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [started], timeout: 2)
        let rejected = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(rejected["state"] as? String, "missing")
        gate.resolve(())
        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["review"])
    }

    func testRejectedRequestCannotReappearAfterSuspendedCatalogValidation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 707, provider: .ethereum), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let started = expectation(description: "Catalog validation started")
        let gate = makeGate()
        var catalogReads = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                catalogReads += 1
                if catalogReads == 2 {
                    started.fulfill()
                    await gate.wait()
                }
                return catalog
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: PreparationRecordingDappRequestProcessor())
        )
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        let pending = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [started], timeout: 2)
        let rejected = await controller.dispatchJSON(request: try popupCommand(
            subject: "rejectRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(rejected["state"] as? String, "missing")
        gate.resolve(())
        let completed = await pending.value
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["review"])
    }

    func testLateCatalogFailureCannotDiscardAuthenticatingSession() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 708, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        let catalogStarted = expectation(description: "Cached catalog validation started")
        let authenticationStarted = expectation(description: "Authentication started")
        let catalogGate = makeGate()
        let authenticationGate = makeGate()
        var suspendCatalog = false
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                if suspendCatalog {
                    suspendCatalog = false
                    catalogStarted.fulfill()
                    await catalogGate.wait()
                    return nil
                }
                return catalog
            }, unlockWallets: { _, _ in
                authenticationStarted.fulfill()
                await authenticationGate.wait()
                return .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                preparations += 1
                return .approval(.approveMessage(SignMessageAction(
                    subject: .signPersonalMessage, walletId: "wallet", account: account,
                    meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                )))
            })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let read = try popupCommand(subject: "getApprovalState", id: snapshot.handle.id,
                                    requestToken: snapshot.handle.requestToken)
        suspendCatalog = true
        let pendingRead = Task { await controller.dispatchJSON(request: read, profileIdentifier: nil) }
        await fulfillment(of: [catalogStarted], timeout: 2)
        let approve = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let pendingApproval = Task { await controller.dispatchJSON(request: approve, profileIdentifier: nil) }
        await fulfillment(of: [authenticationStarted], timeout: 2)
        catalogGate.resolve(())
        _ = await pendingRead.value
        authenticationGate.resolve(())
        let completed = await pendingApproval.value
        XCTAssertEqual(completed["state"] as? String, "review")
        XCTAssertEqual(preparations, 1)
        XCTAssertNotEqual((completed["review"] as? [String: Any])?["reviewToken"] as? String, token)
    }

    func testNativeDeliveryFencesCachedTransactionMutations() async throws {
        let mutations: [(String, [String: Any]?)] = [
            ("retryTransaction", nil),
            ("applyTransactionEdits", ["mode": "custom", "nonce": "1", "gasPriceGwei": "2"]),
            ("setTransactionSpeed", ["interaction": "ended", "value": 120]),
        ]
        for (subject, payload) in mutations {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 706, provider: .ethereum, method: "signTransaction"
            ), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                transactionApprovalOperations: TransactionApprovalOperations(
                    prepare: { _, _, _ in
                        preparations += 1
                        let source = PopupPreparationSource()
                        source.fail(.gasPriceUnavailable)
                        return source.stream
                    },
                    preflight: { transaction, _ in
                        XCTFail("A mutation must not preflight")
                        return .unavailable(popupTransactionEstimate())
                    }
                ),
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    .approval(popupTransactionAction())
                })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            await store.setNativeDeliveryReceipt(.init(
                nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                owner: popupNativeDeliveryOwner()
            ), handle: snapshot.handle)

            let response = await controller.dispatchJSON(request: try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: payload
            ), profileIdentifier: nil)

            XCTAssertEqual(response["status"] as? String, "ignored", subject)
            XCTAssertEqual(response["state"] as? String, "working", subject)
            XCTAssertEqual(preparations, 1, subject)
        }
    }

    func testPrivatePopupCommandsNeverExposeStoredReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 703, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        _ = try await materializeToken(controller: controller, snapshot: snapshot)
        let reads = await store.loadCount()
        for subject in ["getApprovalState", "retryApproval", "rejectRequest"] {
            let command = try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let reply = popupResponseJSON(controller.privateBrowsingResponse(for: command))
            XCTAssertEqual(Set(reply.keys), ["status", "approval"])
            XCTAssertEqual(reply["status"] as? String, "ignored")
            XCTAssertTrue(reply["approval"] is NSNull)
        }
        let readsAfter = await store.loadCount()
        XCTAssertEqual(readsAfter, reads)
    }

    func testUnavailableStoreNeverLooksLikeCompletedRequest() async throws {
        let store = try ApprovalStoreTestFixture()
        addTeardownBlock { try? await store.cleanup() }
        let snapshot = try await enqueue(popupSnapshot(id: 704, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        try await store.cleanup()
        for subject in ["getApprovalState", "retryApproval", "rejectRequest"] {
            let command = try popupCommand(
                subject: subject, id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let reply = popupResponseJSON(await controller.dispatch(request: command, profileIdentifier: nil))
            XCTAssertEqual(reply["status"] as? String, "unavailable")
            XCTAssertTrue(reply["approval"] is NSNull)
        }
    }

    func testRequestScopeInvalidatesOwnedAccessOnceWithoutClearingBorrowedCatalog() {
        for explicitlyInvalidate in [false, true] {
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let owned = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
            var scoped: WalletSigningPreparation? = makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(approvedAccount: popupTestAccountDescriptor()),
                isCurrent: { true },
                sign: { operation, _ in await owned.sign(operation) },
                retireSigningMaterial: { owned.retireSigningMaterial() },
                commit: .vault(acquire: { WalletExecutionLease(release: {}) })
            )
            weak let scopedReference = scoped

            XCTAssertTrue(scoped?.validateCurrent() == true)
            if explicitlyInvalidate {
                scoped?.invalidate()
                scoped?.invalidate()
                XCTAssertFalse(scoped?.validateCurrent() == true)
                XCTAssertEqual(owned.retirementCount, 1)
            }
            scoped = nil

            XCTAssertNil(scopedReference)
            XCTAssertEqual(owned.retirementCount, 1)
            XCTAssertEqual(catalog.orderedAccounts.count, 1)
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

    func testSigningValidationRollbackDoesNotAcquireWalletLease() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 602)
        var acquisitions = 0
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in .rollback }) { _ in
                    .immediate(.failure(.internalError))
                }
            )
        )
        let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                ),
                commit: .vault(acquire: { acquisitions += 1; return WalletExecutionLease(release: {}) })
            ))
        XCTAssertEqual(result, .abandoned)
        XCTAssertEqual(acquisitions, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testOrdinarySigningClaimRejectsNativeCommitBeforeResolution() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 612)
        let session = makeWalletSigningPreparationForTesting(
            scope: walletSigningScopeForTesting(
                approvedAccount: popupTestAccountDescriptor(), handle: setup.claim.handle,
                deadline: setup.claim.executionDeadline
            ),
            sign: { _, _ in
                XCTFail("An ordinary claim must reject native signing access")
                return .failure(.failedToSign)
            },
            commit: .native
        )
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An ordinary claim must not execute with native commit authority")
                return .rollback
            })
        ))

        let result = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: setup.consent, signing: session)
        }, resolve: { _ in
            XCTFail("Commit policy must be checked before resolving the approval")
            return .approved(setup.approval)
        })

        XCTAssertEqual(result, .finished(.abandoned))
        XCTAssertFalse(session.validateCurrent())
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testUnavailableVaultCommitAbandonsOrdinaryAndNativeClaims() async throws {
        for native in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 613, native: native)
            var acquisitions = 0
            let session = makeWalletSigningPreparationForTesting(
                scope: WalletSigningScope(
                    handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                    signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                ),
                commit: .vault(acquire: { acquisitions += 1; return nil })
            )
            let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                    approvedFailureForTesting(.userRejected, permit: permit)
                })
            ))

            let result = await execute(executor, setup: setup, signing: session)

            XCTAssertEqual(result, .abandoned)
            XCTAssertEqual(acquisitions, 1)
            XCTAssertFalse(session.validateCurrent())
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
        }
    }

    func testUnavailablePreparationAbandonsOrdinaryAndNativeClaimsBeforeResolution() async throws {
        for native in [false, true] {
            for invalidated in [false, true] {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 614, native: native)
                let source = TestWalletSigningSource(
                    approvedAccount: popupTestAccountDescriptor(),
                    isCurrent: { invalidated },
                    sign: { _, _ in
                        XCTFail("Unavailable preparation must not sign")
                        return .failure(.authorizationUnavailable)
                    },
                    commit: native ? .native : .vault(acquire: {
                        XCTFail("Unavailable preparation must not acquire a commit lease")
                        return nil
                    })
                )
                let preparation = WalletSigningPreparation(
                    source: source,
                    scope: WalletSigningScope(
                        handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                        signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                    )
                )
                if invalidated { preparation.invalidate() }
                var resolutions = 0
                var authorizations = 0
                await store.setAuthorizationHook { authorizations += 1 }
                let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()))

                let result = await executor.execute(
                    claim: setup.claim,
                    prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                        .ready(consent: setup.consent, signing: preparation)
                    },
                    resolve: { _ in
                        resolutions += 1
                        return .approved(setup.approval)
                    }
                )

                XCTAssertEqual(result, .finished(.abandoned))
                XCTAssertEqual(resolutions, 0)
                XCTAssertEqual(authorizations, 0)
                XCTAssertFalse(preparation.validateCurrent())
                XCTAssertEqual(source.materialRetirementCount, 1)
                XCTAssertEqual(source.invalidationCount, 1)
                let events = await store.events()
                XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
            }
        }
    }

    func testSessionUsesFourDisposablePhasesAndOneReviewToken() throws {
        let session = try makeSession()
        let initialToken = session.reviewToken

        let token = try XCTUnwrap(session.beginApproval())
        guard case .working = session.publicPresentation else { return XCTFail("Expected claiming presentation") }
        XCTAssertNotEqual(token, initialToken)

        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertFalse(session.beginAuthentication(token: token))
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertTrue(session.hasActiveClaim)
        XCTAssertTrue(session.beginAuthentication(token: token))
        guard case .authenticating = session.publicPresentation else { return XCTFail("Expected authentication presentation") }
        XCTAssertTrue(session.finishAuthentication(token: token))
        guard case .working = session.publicPresentation else { return XCTFail("Expected working presentation") }
        XCTAssertTrue(session.returnToReview(token: token))
        guard case .review(let review) = session.publicPresentation else { return XCTFail("Expected review presentation") }
        XCTAssertEqual(review.reviewToken, session.reviewToken)
        XCTAssertFalse(session.hasActiveClaim)

        session.fail(.failedToLoad)
        guard case .error(let message, let actions) = session.publicPresentation else { return XCTFail("Expected error presentation") }
        XCTAssertEqual(message, .failedToLoad)
        XCTAssertEqual(actions, [.retry, .reject])
    }

    func testStaleReviewTokenCannotMutateSession() throws {
        let session = try makeSession()
        let token = try XCTUnwrap(session.beginApproval())
        let stale = UUID()

        XCTAssertFalse(session.acceptClaim(token: stale))
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertFalse(session.beginAuthentication(token: stale))
        session.fail(.approvalInterrupted, token: stale)
        guard case .working = session.publicPresentation else { return XCTFail("Stale actions changed the presentation") }
    }

    func testMaterialReviewChangesRotateTheSingleReviewToken() throws {
        let session = try makeSession()
        let first = session.reviewToken
        let firstRevision = session.presentationRevision
        session.rotateReviewToken()
        XCTAssertNotEqual(session.reviewToken, first)
        XCTAssertEqual(session.presentationRevision, firstRevision + 1)

        let active = try XCTUnwrap(session.beginApproval())
        session.rotateReviewToken()
        XCTAssertEqual(session.reviewToken, active)
        XCTAssertEqual(session.presentationRevision, firstRevision + 2)
    }

    func testSessionPreservesFeedbackAcrossAuthentication() throws {
        let session = try makeSession()
        session.setFeedback(.addAccountToConnect)
        XCTAssertEqual(session.feedback, .addAccountToConnect)
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertNil(session.feedback)
        XCTAssertTrue(session.acceptClaim(token: token))
        session.setFeedback(.approvalInterrupted)
        XCTAssertTrue(session.beginAuthentication(token: token))
        XCTAssertEqual(session.feedback, .approvalInterrupted)
        XCTAssertTrue(session.finishAuthentication(token: token))
        XCTAssertTrue(session.returnToReview(token: token))
        XCTAssertEqual(session.feedback, .approvalInterrupted)
        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertNotEqual(session.reviewToken, token)
        XCTAssertFalse(session.returnToReview(token: token))
    }

    func testSessionCanReturnToReviewFromUnclaimedAndFailedAttempts() throws {
        let session = try makeSession()
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertTrue(session.returnToReview(token: token))
        guard case .review = session.publicPresentation else { return XCTFail("Expected review after abandoning claim") }
        let freshToken = session.reviewToken
        XCTAssertNotEqual(freshToken, token)
        session.fail(.failedToLoad, token: token)
        guard case .review = session.publicPresentation else { return XCTFail("Stale failure replaced the review") }
        XCTAssertFalse(session.returnToReview(token: token))
        session.fail(.failedToLoad, token: freshToken)
        XCTAssertTrue(session.returnToReview(token: freshToken))
        XCTAssertEqual(session.feedback, .failedToLoad)
        XCTAssertFalse(session.hasActiveClaim)
        XCTAssertNotEqual(session.reviewToken, freshToken)
    }

    func testMobileDeadlineRollsBackAtEveryExactPrecommitBoundary() async throws {
        enum Boundary: CaseIterable { case postValidation, responseCompletion, broadcastCheckpoint }
        for (index, boundary) in Boundary.allCases.enumerated() {
            let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
            let leaseReleases = LockedTestValue(0)
            let store = try makeStore(clock: { clock.date })
            let setup = try await makeExecutionSetup(store: store, id: 450 + index)
            let deadline = setup.claim.executionDeadline
            if boundary == .responseCompletion { await store.setPermitCompletionHook { clock.setDate(deadline) } }
            if boundary == .broadcastCheckpoint { await store.setBroadcastCheckpointHook { clock.setDate(deadline) } }
            let processor = CompactPopupProcessor(execute: { _, _, signer, permit in
                boundary == .broadcastCheckpoint ? await popupPreparedBroadcast(permit: permit, signer: signer)
                    : approvedFailureForTesting(.internalError, permit: permit)
            }) { _ in .immediate(.failure(.internalError)) }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: processor,
                    broadcaster: PopupBroadcastSender { _, _ in
                        XCTFail("Expired broadcast must not be sent")
                        return .submissionUnknown(.ethereum(.transport))
                    },
                    clock: { clock.date }
                )
            )
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle, deadline: deadline
                    ),
                    commit: .vault(acquire: {
                        if boundary == .postValidation { clock.setDate(deadline) }
                        return WalletExecutionLease { leaseReleases.withValue { $0 += 1 } }
                    }), clock: { clock.date }
                ))
            XCTAssertEqual(result, boundary == .responseCompletion ? .ownershipLost : .abandoned)
            XCTAssertEqual(leaseReleases.value, 1)
            let events = await store.events()
            XCTAssertEqual(events, boundary == .responseCompletion ? ["claim"] : ["claim", "abandon"])
            let recovered = try await store.snapshot(handle: setup.snapshot.handle)
            XCTAssertEqual(recovered.phase, .queued)
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertNil(response)
            let checkpointed = await store.checkpointApprovalWasCommitted(handle: setup.snapshot.handle)
            XCTAssertFalse(checkpointed)
        }
    }

    func testBroadcastStillSendsWhenDeadlineExpiresAfterCheckpoint() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 455)
        let deadline = setup.claim.executionDeadline
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    await popupPreparedBroadcast(permit: permit, signer: signer)
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    await store.record("send")
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                },
                clock: { clock.date }
            )
        )
        let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle, deadline: deadline
                ),
                commit: .vault(acquire: { WalletExecutionLease { clock.setDate(deadline) } }),
                clock: { clock.date }
            ))
        XCTAssertEqual(result, .persisted)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "checkpoint", "send", "complete"])
        let code = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(code, 4001)
    }

    func testExecutionLeaseCoversDurableCommitAndEndsBeforeBroadcast() async throws {
        for broadcasts in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: broadcasts ? 454 : 453)
            let state = CompactExecutionLeaseState()
            await store.setPermitCompletionHook { state.observeDurableCommit() }
            await store.setBroadcastCheckpointHook { state.observeDurableCommit() }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        broadcasts ? await popupPreparedBroadcast(permit: permit, signer: signer)
                            : approvedFailureForTesting(.internalError, permit: permit)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                        state.observeBroadcast()
                        return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                    })
            )
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                        deadline: setup.claim.executionDeadline
                    ),
                    commit: .vault(acquire: { WalletExecutionLease { state.release() } })
                ))
            XCTAssertEqual(result, .persisted)
            XCTAssertTrue(state.wasHeldAtDurableCommit)
            XCTAssertTrue(state.isReleased)
            if broadcasts { XCTAssertTrue(state.wasReleasedBeforeBroadcast) }
        }
    }

    func testExecutorMapsClaimAbandonmentOutcomes() async throws {
        let outcomes: [(ExtensionBridge.StoreMutationResult, DurableApprovalExecutor.Result)] = [
            (.persisted, .abandoned),
            (.ownershipLost, .ownershipLost),
            (.retryablePersistenceFailure, .retryablePersistenceFailure),
        ]
        for (release, expected) in outcomes {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 611, signing: false)
            if release != .persisted { await store.forceNextAbandonResult(release) }
            let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("An unprepared approval must not execute")
                    return .rollback
                })
            ))
            let result = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                .abandon
            }, resolve: { _ in
                XCTFail("An unprepared approval must not resolve consent")
                return .abandon
            })
            XCTAssertEqual(result, .finished(expected))
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
            if FileManager.default.fileExists(atPath: lockURL.path) {
                XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
            }
        }
    }

    func testCancellationBeforePreparationReturnsOrdinaryAbandonment() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 731, signing: false)
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()))
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await executor.execute(claim: setup.claim, prepare: { _ in
                XCTFail("Canceled execution must not enter preparation")
                return .stopped("unreachable")
            }, resolve: { _ in
                XCTFail("Canceled execution must not resolve consent")
                return .abandon
            })
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .finished(.abandoned))
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testStoppedPreparationPreservesReasonAndClaimReleaseOutcome() async throws {
        enum Stop: CaseIterable, Equatable, Sendable {
            case notAccepted, authenticationCancelled, feeCorrectionRequired
        }
        for reason in Stop.allCases {
            for release in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 730, signing: false)
                if release != .persisted { await store.forceNextAbandonResult(release) }
                let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                        XCTFail("Stopped preparation must not execute")
                        return .rollback
                    })
                ))
                let outcome = await executor.execute(claim: setup.claim, prepare: { _ in
                    .stopped(reason)
                }, resolve: { _ in
                    XCTFail("Stopped preparation must not resolve consent")
                    return .abandon
                })
                XCTAssertEqual(outcome, .preparationStopped(reason: reason, release: release))
                let events = await store.events()
                XCTAssertEqual(events, ["claim", "abandon"])
                let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
                if FileManager.default.fileExists(atPath: lockURL.path) {
                    XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
                }
                let replay = await executor.execute(claim: setup.claim, prepare: { _ in
                    XCTFail("Released preparation cannot be entered again")
                    return .stopped(reason)
                }, resolve: { _ in
                    XCTFail("Released preparation cannot resolve consent")
                    return .abandon
                })
                XCTAssertEqual(replay, .finished(.ownershipLost))
                let replayEvents = await store.events()
                XCTAssertEqual(replayEvents, events)
            }
        }
    }

    func testCorrectionReviewRequiresCurrentBindingCatalogAndNetwork() async throws {
        enum Change: CaseIterable { case none, catalog, missingNetwork, endpoint, binding }
        for change in Change.allCases {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 726, provider: .ethereum, method: "signTransaction"), in: store)
            let other = try await enqueue(popupSnapshot(id: 727, provider: .ethereum, method: "signTransaction"), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var currentCatalog = catalog
            let network = popupTransactionNetwork()
            var currentNetwork: ApprovalNetworkResolution = .resolved(.init(network: network, source: .custom))
            let signer = PopupSigningProbe(sign: { _ in
                XCTFail("A correction cannot sign")
                return .failure(.failedToSign)
            })
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { currentCatalog }) { _, authorization in
                    .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        sign: { operation, _ in await signer.sign(operation) },
                        retireSigningMaterial: { signer.retireSigningMaterial() }
                    ))
                },
                loadsTransactionContext: false,
                transactionApprovalOperations: .init(prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    let prepared = popupPreparedTransaction(transaction)
                    source.yieldPreparedFields(prepared)
                    source.ready()
                    return source.stream
                }, preflight: { transaction, _ in
                    switch change {
                    case .none: break
                    case .catalog: currentCatalog = WalletReviewCatalog(account: popupTestAccount())
                    case .missingNetwork: currentNetwork = .missing
                    case .endpoint:
                        currentNetwork = .resolved(.init(network: EthereumNetwork(
                            chainId: network.chainId, name: network.name, symbol: network.symbol,
                            nativeCurrencyDecimals: 18,
                            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!),
                            isTestnet: true, mightShowPrice: false, explorer: nil
                        ), source: .custom))
                    case .binding:
                        await store.transformNextLoad { value in
                            .init(handle: value.handle, state: value.state, nativeDeliveryNonce: value.nativeDeliveryNonce,
                                  host: value.host, configurationKey: value.configurationKey, revisions: value.revisions,
                                  createdAt: value.createdAt, enqueueAttempt: value.enqueueAttempt,
                                  sequence: value.sequence, requestBinding: other.requestBinding)
                        }
                    }
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    return .walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate())
                }),
                approvalNetworkResolver: { _ in currentNetwork },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("A correction cannot execute")
                    return .rollback
                }) { _ in .approval(popupTransactionAction()) })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let result = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken,
                reviewToken: token, payload: [:]
            ), profileIdentifier: nil)
            XCTAssertEqual(result["status"] as? String, "ok")
            XCTAssertEqual(signer.retirementCount, 1)
            XCTAssertTrue(signer.operations.isEmpty)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            if change == .none {
                let review = try XCTUnwrap(result["review"] as? [String: Any])
                XCTAssertNotEqual(review["reviewToken"] as? String, token)
                XCTAssertNotNil(review["notice"])
            } else {
                XCTAssertEqual(result["state"] as? String, "error")
                XCTAssertNil(result["review"])
            }
        }
    }

    func testCatalogResolutionDeadlineReleasesClaimAndDiscardsLateApproval() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 610, signing: false)
        let gate = makeGate()
        let started = expectation(description: "catalog refresh started")
        let finished = expectation(description: "catalog deadline returned before refresh")
        let late = expectation(description: "late catalog refresh discarded")
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("A catalog result arriving after the deadline must not execute")
                    return .rollback
                }),
                clock: { setup.claim.executionDeadline.addingTimeInterval(-0.01) }
            )
        )
        let task = Task {
            let result = await executor.execute(
                claim: setup.claim,
                prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in .ready(consent: setup.consent, signing: nil) },
                resolve: { _ in
                    started.fulfill()
                    await gate.wait()
                    XCTAssertTrue(Task.isCancelled)
                    late.fulfill()
                    return .approved(setup.approval)
                }
            )
            XCTAssertEqual(result, .finished(.abandoned))
            finished.fulfill()
        }
        await fulfillment(of: [started, finished], timeout: 1)
        let beforeLateResult = await store.events()
        XCTAssertEqual(beforeLateResult, ["claim", "abandon"])
        gate.resolve(())
        await task.value
        await fulfillment(of: [late], timeout: 1)
        let afterLateResult = await store.events()
        XCTAssertEqual(afterLateResult, beforeLateResult)
    }

    func testOperationTimeoutReturnsBeforeUncooperativeWorkAndNeverSendsLateBroadcast() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
        let store = try makeStore(clock: { clock.date })
        let setup = try await makeExecutionSetup(store: store, id: 456)
        let gate = makeGate()
        let deadlineGate = makeGate()
        let started = expectation(description: "signed broadcast prepared before operation stalls")
        let finished = expectation(description: "timed out before gate opened")
        let late = expectation(description: "late operation returned")
        clock.setDate(setup.claim.executionDeadline.addingTimeInterval(-0.1))
        var leases = 0
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    let prepared = await popupPreparedBroadcast(permit: permit, signer: signer)
                    guard case .broadcast = prepared else {
                        XCTFail("Expected a signed broadcast before the operation stalls")
                        return .rollback
                    }
                    started.fulfill()
                    await gate.wait()
                    XCTAssertTrue(Task.isCancelled)
                    late.fulfill()
                    return prepared
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    XCTFail("Late prepared broadcast must not send")
                    return .submissionUnknown(.ethereum(.transport))
                },
                clock: { clock.date },
                waitForExecutionDeadline: { deadline in
                    await deadlineGate.wait()
                    guard !Task.isCancelled else { return }
                    clock.setDate(deadline)
                }
            )
        )
        let task = Task { @MainActor in
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(
                    scope: walletSigningScopeForTesting(
                        approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                        deadline: setup.claim.executionDeadline
                    ),
                    commit: .vault(acquire: { leases += 1; return WalletExecutionLease(release: {}) }),
                    clock: { clock.date }
                ))
            XCTAssertEqual(result, .abandoned)
            finished.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        deadlineGate.resolve(())
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertEqual(leases, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        gate.resolve(())
        await task.value
        await fulfillment(of: [late], timeout: 1)
        let after = await store.events()
        XCTAssertEqual(after, events)
    }

    func testExpiredOperationDeadlineNeverStartsWorkOrAcquiresLease() async throws {
        for kind in ["ordinary", "mobile", "native"] {
            for offset in [0.0, 1.0] {
                let clock = TestClock(date: Date(timeIntervalSince1970: 1_700_000_000))
                let store = try makeStore(clock: { clock.date })
                let setup = try await makeExecutionSetup(store: store, id: 457, native: kind == "native", signing: kind != "ordinary")
                let executor = DurableApprovalExecutor(
                    store: store,
                    environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                            XCTFail("Expired operation must not start")
                            return .rollback
                        }) { _ in .immediate(.failure(.internalError)) },
                        clock: { setup.claim.executionDeadline.addingTimeInterval(offset) }
                    )
                )
                let result: DurableApprovalExecutor.Result
                if kind == "ordinary" {
                    result = await execute(executor, setup: setup, signing: nil)
                } else {
                    let session = makeWalletSigningPreparationForTesting(
                        scope: walletSigningScopeForTesting(
                            approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                            deadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                        ),
                        sign: { _, _ in
                            XCTFail("Expired operation must not sign"); return .failure(.failedToSign)
                        },
                        commit: kind == "native" ? .native : .vault(acquire: { XCTFail("Expired operation must not acquire a lease"); return nil }),
                        clock: { setup.claim.executionDeadline.addingTimeInterval(offset) }
                    )
                    defer { session.invalidate() }
                    result = await execute(executor, setup: setup, signing: session)
                }
                XCTAssertEqual(result, .abandoned)
                let events = await store.events()
                XCTAssertEqual(events, [kind == "native" ? "nativeClaim" : "claim", "abandon"])
            }
        }
    }

    func testCallerCancellationAfterCheckpointPersistsTheBroadcastResult() async throws {
        for native in [false, true] {
            let busy = LockedTestValue(false)
            var operations = AuthorityFileLock.Operations.live
            operations.flock = { descriptor, operation in
                if operation & LOCK_EX != 0 && busy.withValue({ pending in
                    defer { pending = false }
                    return pending
                }) { throw POSIXError(.EAGAIN) }
                try AuthorityFileLock.Operations.live.flock(descriptor, operation)
            }
            let store = try ApprovalStoreTestFixture(lockOperations: operations)
            addTeardownBlock { try await store.cleanup() }
            await store.setPermitCompletionHook { busy.value = true }
            let setup = try await makeExecutionSetup(store: store, id: 607, native: native)
            let gate = makeGate()
            let started = expectation(description: "broadcast started after checkpoint")
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        await popupPreparedBroadcast(permit: permit, signer: signer)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                            await store.record("send")
                            started.fulfill()
                            await gate.wait()
                            XCTAssertFalse(Task.isCancelled)
                            return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                        })
            )
            let task = Task { @MainActor in
                await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: native))
            }
            await fulfillment(of: [started], timeout: 1)
            task.cancel()
            gate.resolve(())
            let taskResult = await task.value
            XCTAssertEqual(taskResult, .persisted)
            XCTAssertFalse(busy.value)
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "checkpoint", "send", "complete"])
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertEqual(response?["approvalCommitted"] as? Bool, true)
            XCTAssertEqual((response?["error"] as? [String: Any])?["code"] as? Int, 4001)

        }
    }

    func testCancellationAtCommittedCheckpointStillStartsBroadcastOnce() async throws {
        for native in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: 608, native: native)
            await store.setBroadcastCheckpointCommittedHook { withUnsafeCurrentTask { $0?.cancel() } }
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                        await popupPreparedBroadcast(permit: permit, signer: signer)
                    }) { _ in .immediate(.failure(.internalError)) },
                    broadcaster: PopupBroadcastSender { _, _ in
                            XCTAssertFalse(Task.isCancelled)
                            await store.record("send")
                            return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                        })
            )
            let task = Task { @MainActor in
                await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: native))
            }
            let taskResult = await task.value
            XCTAssertEqual(taskResult, .persisted)
            XCTAssertTrue(task.isCancelled)
            let events = await store.events()
            XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "checkpoint", "send", "complete"])
            let response = await store.response(handle: setup.snapshot.handle)
            XCTAssertEqual(response?["approvalCommitted"] as? Bool, true)

        }
    }

    func testCopiedClaimCannotPrepareTwiceAcrossExecutors() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 609)
        let gate = makeGate()
        let started = expectation(description: "original preparation started")
        let access = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
        let signer = makeWalletSigningPreparationForTesting(
            scope: walletSigningScopeForTesting(
                approvedAccount: popupTestAccountDescriptor(), handle: setup.claim.handle,
                deadline: setup.claim.executionDeadline
            ),
            isCurrent: { true },
            sign: { operation, _ in await access.sign(operation) },
            retireSigningMaterial: { access.retireSigningMaterial() },
            commit: .vault(acquire: { WalletExecutionLease(release: {}) })
        )
        var preparations = 0
        var executions = 0
        let processor = CompactPopupProcessor(execute: { _, _, _, permit in
            executions += 1
            return approvedFailureForTesting(.userRejected, permit: permit)
        }) { _ in .immediate(.failure(.internalError)) }
        let original = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let duplicate = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let task = Task { @MainActor in
            await original.execute(claim: setup.claim, prepare: { context -> DurableApprovalExecutor.Preparation<Never> in
                preparations += 1
                XCTAssertEqual(context.handle, setup.claim.handle)
                XCTAssertEqual(context.executionDeadline, setup.claim.executionDeadline)
                started.fulfill()
                await gate.wait()
                return .ready(consent: setup.consent, signing: signer)
            }, resolve: { _ in .approved(setup.approval) })
        }
        await fulfillment(of: [started], timeout: 1)
        let copiedClaim = setup.claim
        let duplicateResult = await duplicate.execute(claim: copiedClaim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            XCTFail("A copied claim must not start another authentication or preparation")
            return .ready(consent: setup.consent, signing: signer)
        }, resolve: { _ in
            XCTFail("A copied claim must not resolve the original approval")
            return .approved(setup.approval)
        })
        XCTAssertEqual(duplicateResult, .finished(.ownershipLost))
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(access.retirementCount, 0)
        XCTAssertTrue(signer.validateCurrent())
        let before = await store.events()
        XCTAssertEqual(before, ["claim"])
        let lockURL = await store.operationLockURL(handle: setup.claim.handle)
        XCTAssertFalse(try popupOperationLockIsAvailable(at: lockURL))

        gate.resolve(())
        let result = await task.value
        XCTAssertEqual(result, .finished(.persisted))
        XCTAssertEqual(executions, 1)
        XCTAssertEqual(access.retirementCount, 1)
        let after = await store.events()
        XCTAssertEqual(after, ["claim", "complete"])
    }

    func testDuplicateExecutionCannotReleaseTheOriginalPermit() async throws {
        for signing in [false, true] {
            let store = try makeStore()
            let setup = try await makeExecutionSetup(store: store, id: signing ? 604 : 603, signing: signing)
            let gate = makeGate()
            let started = expectation(description: "original execution started")
            var executions = 0
            let executor = DurableApprovalExecutor(
                store: store,
                environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                        executions += 1
                        started.fulfill()
                        await gate.wait()
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }) { _ in .immediate(.failure(.internalError)) }
                )
            )
            let session = makeWalletSigningPreparationForTesting(
                scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                )
            )
            defer { session.invalidate() }
            let task = Task { @MainActor in
                signing ? await execute(executor, setup: setup, signing: session)
                    : await execute(executor, setup: setup, signing: nil)
            }
            await fulfillment(of: [started], timeout: 1)
            let duplicate = signing
                ? await execute(executor, setup: setup, signing: session)
                : await execute(executor, setup: setup, signing: nil)
            XCTAssertEqual(duplicate, .ownershipLost)
            if signing { XCTAssertFalse(session.validateCurrent()) }
            let lockURL = await store.operationLockURL(handle: setup.snapshot.handle)
            XCTAssertFalse(try popupOperationLockIsAvailable(at: lockURL))
            guard case .found(let held) = await store.load(handle: setup.snapshot.handle) else {
                gate.resolve(()); _ = await task.value
                return XCTFail("Expected original execution")
            }
            XCTAssertEqual(held.phase, .approving)
            gate.resolve(())
            let taskResult = await task.value
        XCTAssertEqual(taskResult, .persisted)
            XCTAssertEqual(executions, 1)
        }
    }

    func testExecutorReleasesUnapprovedLeaseWhenAuthorizationAndAbandonFail() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 606, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextAuthorization()
        await store.forceNextAbandonResult(.retryablePersistenceFailure)
        let controller = popupController(store: store)
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        let lockURL = await store.operationLockURL(handle: snapshot.handle)
        if FileManager.default.fileExists(atPath: lockURL.path) {
            XCTAssertTrue(try popupOperationLockIsAvailable(at: lockURL))
        }
        guard case .found(let recovered) = await store.load(handle: snapshot.handle) else {
            return XCTFail("Expected recoverable claim")
        }
        XCTAssertEqual(recovered.phase, .queued)
    }

    func testCallerCancellationStopsUncommittedWorkAndDisposesLateResults() async throws {
        for native in [false, true] {
            for phase in ["resolution", "execution", "signing", "lease"] where !native || phase != "lease" {
                let store = try makeStore()
                let setup = try await makeExecutionSetup(store: store, id: 458, native: native)
                let gate = makeGate()
                let started = expectation(description: "cancellation boundary reached")
                let finished = expectation(description: "cancellation settles before late work")
                let late = expectation(description: "late work returned")
                let releases = LockedTestValue(0)
                let session = makeWalletSigningPreparationForTesting(
                    scope: WalletSigningScope(
                        handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                        signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
                    ),
                    sign: { operation, _ in
                        let result = walletSigningResultForTesting(operation)
                        if phase == "signing" {
                            started.fulfill()
                            await gate.wait()
                            late.fulfill()
                            XCTAssertTrue(Task.isCancelled)
                        }
                        return result
                    },
                    commit: native ? .native : .vault(acquire: {
                        if phase == "lease" {
                            started.fulfill()
                            await gate.wait()
                            late.fulfill()
                        }
                        return WalletExecutionLease { releases.withValue { $0 += 1 } }
                    })
                )
                let executor = DurableApprovalExecutor(
                    store: store,
                    environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                            if phase == "signing" {
                                return await popupPreparedBroadcast(permit: permit, signer: signer)
                            }
                            if phase == "execution" {
                                started.fulfill()
                                await gate.wait()
                                late.fulfill()
                                XCTAssertTrue(Task.isCancelled)
                            }
                            return approvedFailureForTesting(.userRejected, permit: permit)
                        }))
                )
                let task = Task { @MainActor in
                    let result = await executor.execute(
                        claim: setup.claim,
                        prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                            .ready(consent: setup.consent, signing: session)
                        },
                        resolve: { _ in
                            if phase == "resolution" {
                                started.fulfill()
                                await gate.wait()
                                late.fulfill()
                                XCTAssertTrue(Task.isCancelled)
                            }
                            return .approved(setup.approval)
                        })
                    finished.fulfill()
                    return result
                }
                await fulfillment(of: [started], timeout: 1)
                task.cancel()
                await fulfillment(of: [finished], timeout: 1)
                let result = await task.value
                XCTAssertEqual(result, .finished(.abandoned))
                XCTAssertFalse(session.validateCurrent())
                XCTAssertFalse(setup.consent.authorizationIsAvailable)
                let events = await store.events()
                XCTAssertEqual(events, [native ? "nativeClaim" : "claim", "abandon"])
                gate.resolve(())
                await fulfillment(of: [late], timeout: 1)
                if phase == "lease" {
                    try await waitForCondition { releases.value == 1 }
                } else {
                    XCTAssertEqual(releases.value, 0)
                }
                let after = await store.events()
                XCTAssertEqual(after, events)
                let recovered = try await store.snapshot(handle: setup.snapshot.handle)
                XCTAssertEqual(recovered.phase, native ? .responded : .queued)
            }
        }
    }

    func testStoppedEthereumDispatchReleasesCheckpointedNonce() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 459, automaticNonce: "0x0")
        let executor = DurableApprovalExecutor(store: store, environment: popupExecutionEnvironment(
            requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                await popupPreparedBroadcast(permit: permit, signer: signer)
            }),
            broadcaster: PopupBroadcastSender { _, _ in
                XCTFail("Stopped dispatch reached the broadcaster")
                return .submissionUnknown(.ethereum(.transport))
            },
            hooks: .init(checkpoint: { point, _ in
                if point == .beforeDispatch { throw CancellationError() }
            }, event: { _ in })
        ))
        let result = await execute(executor, setup: setup, signing: makeExecutionSigningSession(setup, native: false))
        XCTAssertEqual(result, .persisted)
        let response = await store.response(handle: setup.snapshot.handle)
        let error = try XCTUnwrap(response?["error"] as? [String: Any])
        XCTAssertNil(error["data"])
        guard case .rejected? = store.nonceOutcome(for: setup.snapshot.handle) else {
            return XCTFail("Expected a definitive rejection for the undispatched transaction")
        }
    }

    func testZeroBroadcastTimeoutPersistsRecoveryWithoutLateRedispatch() async throws {
        let store = try makeStore()
        let setup = try await makeExecutionSetup(store: store, id: 459)
        let gate = makeGate()
        let finished = expectation(description: "zero timeout recovery")
        var sendStarted = false
        var recoveryCompleted = false
        let senderReturned = XCTestExpectation(description: "started sender returned")
        let lateSend = expectation(description: "recovery cannot start another send")
        let duplicateCompletion = expectation(description: "recovery completes only once")
        lateSend.isInverted = true
        duplicateCompletion.isInverted = true
        let completions = LockedTestValue(0)
        await store.setPermitCompletionHook {
            let count = completions.withValue { $0 += 1; return $0 }
            if count > 1 { duplicateCompletion.fulfill() }
        }
        let executor = DurableApprovalExecutor(
            store: store,
            environment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                    await popupPreparedBroadcast(permit: permit, signer: signer)
                }) { _ in .immediate(.failure(.internalError)) },
                broadcaster: PopupBroadcastSender { _, _ in
                    if recoveryCompleted { lateSend.fulfill() }
                    sendStarted = true
                    await store.record("send")
                    await gate.wait()
                    senderReturned.fulfill()
                    return .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled))))
                },
                broadcastTimeoutNanoseconds: 0
            )
        )
        let task = Task { @MainActor in
            let result = await execute(executor, setup: setup, signing: makeWalletSigningPreparationForTesting(scope: walletSigningScopeForTesting(
                    approvedAccount: popupTestAccountDescriptor(), handle: setup.snapshot.handle,
                    deadline: setup.claim.executionDeadline
                )))
            XCTAssertEqual(result, .persisted)
            recoveryCompleted = true
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 1)
        let before = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(before, ProviderResponseError.internalErrorCode)
        let startedAtCompletion = sendStarted
        gate.resolve(())
        await task.value
        if sendStarted { await fulfillment(of: [senderReturned], timeout: 2) }
        await fulfillment(of: [lateSend, duplicateCompletion], timeout: 0.1)
        XCTAssertEqual(sendStarted, startedAtCompletion)
        let events = await store.events()
        XCTAssertLessThanOrEqual(events.filter { $0 == "send" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "complete" }.count, 1)
        let after = await store.completedErrorCode(handle: setup.snapshot.handle)
        XCTAssertEqual(after, before)
    }

    func testRecoveryWorkerCommandsUseExactNativeEnvelopes() throws {
        func decode(_ values: [String: Any]) throws -> InternalSafariRequest {
            try JSONDecoder().decode(
                InternalSafariRequest.self,
                from: JSONSerialization.data(withJSONObject: values)
            )
        }
        let listing: [String: Any] = [
            "id": 400,
            "subject": "getRecoveryRequests",
            "workflowVersion": ExtensionBridge.workflowVersion,
        ]
        guard case .worker(.getRecoveryRequests) =
            try decode(listing).command else {
            return XCTFail("Expected a worker-only discovery command")
        }
        let token = UUID().uuidString.lowercased()
        let response: [String: Any] = [
            "id": 401,
            "subject": "pollResponse",
            "workflowVersion": ExtensionBridge.workflowVersion,
            "configurationKey": "https://wallet.example",
            "requestToken": token,
            "maintenance": "interactive",
        ]
        guard case .worker(.pollResponse(let identity)) =
            try decode(response).command else {
            return XCTFail("Expected a worker-only response command")
        }
        XCTAssertEqual(identity.response.token.rawValue, token)
        XCTAssertEqual(identity.response.configurationKey, "https://wallet.example")
        XCTAssertEqual(identity.maintenance, .interactive)
        for extra in ["profileIdentifier", "privateBrowsing", "host", "payload", "revisions", "executionDeadline"] {
            for original in [listing, response] {
                var malformed = original
                malformed[extra] = "untrusted"
                XCTAssertThrowsError(try decode(malformed))
            }
        }
        for field in ["configurationKey", "requestToken", "maintenance"] {
            var malformed = response
            malformed.removeValue(forKey: field)
            XCTAssertThrowsError(try decode(malformed))
        }
    }

    func testTransactionSessionInvalidationCancelsContextAndIgnoresLateResult() async throws {
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: popupReadyTransaction(),
                resolvedNetwork: ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom),
                walletId: "wallet", account: popupTestAccount()
            ),
            operations: unusedPopupTransactionOperations()
        )
        let gate = makeGate()
        let cancellation = PopupCancellationRecorder()
        let started = expectation(description: "context loading started")
        let finished = expectation(description: "late context returned")
        session.loadContext {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.wait()
                finished.fulfill()
                return "1 ETH"
            } onCancel: {
                cancellation.cancel()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        session.invalidate()
        XCTAssertTrue(cancellation.isCancelled)
        gate.resolve(())
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(session.balance)
    }

    func testTransactionSessionCompletesSynchronousPreflightOnce() async throws {
        let session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            source.resolve(.safe(popupTransactionEstimate()))
            source.resolve(.safe(popupTransactionEstimate()))
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        let result = await session.preflight(token)
        guard case .approved(let checked) = result else {
            return XCTFail("Expected approved transaction")
        }
        XCTAssertEqual(checked.review, token.review)
        XCTAssertEqual(checked.transaction.id, session.snapshot.transaction.id)
        XCTAssertEqual(session.snapshot.phase, .finished)
        XCTAssertNil(session.snapshot.notice)
    }

    func testTransactionSessionRejectsDuplicatesAndFreezesPreparationDuringAuthentication()
        async throws {
        var preparationUpdate: ((TransactionDraft) -> Void)?
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var preflightTransaction: TransactionDraft?
        let session = await makeTransactionApprovalSession(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationUpdate = source.yieldPreparedFields
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                preflightTransaction = transaction
                preflightCompletion = source.resolve
                return try await source.value(cancellation: nil)
            }
        )
        let reviewedTransaction = session.snapshot.transaction
        let token = try XCTUnwrap(session.reserveForPreflight())
        XCTAssertEqual(session.snapshot.phase, .reserved)
        var lateTransaction = reviewedTransaction
        lateTransaction.interpretation = "Unreviewed preparation update"
        preparationUpdate?(lateTransaction)
        XCTAssertNil(session.reserveForPreflight())
        XCTAssertEqual(session.snapshot.transaction.interpretation, reviewedTransaction.interpretation)
        XCTAssertNil(preflightCompletion)
        let approvalTask = Task { @MainActor in
            await session.preflight(token)
        }
        try await waitForCondition { preflightCompletion != nil }
        XCTAssertNil(session.reserveForPreflight())
        let duplicate = await session.preflight(token)
        guard case .invalidated = duplicate else { return XCTFail("Expected duplicate rejection") }
        XCTAssertEqual(session.snapshot.phase, .preflighting)
        XCTAssertEqual(preflightTransaction?.interpretation, reviewedTransaction.interpretation)
        preflightCompletion?(.safe(popupTransactionEstimate()))
        guard case .approved = await approvalTask.value else { return XCTFail("Expected approval") }
    }

    func testTransactionSessionInvalidationWinsAlreadyResumedPreflight() async throws {
        var session: PopupTransactionSession!
        session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            source.resolve(.safe(popupTransactionEstimate()))
            session.invalidate()
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        let result = await session.preflight(token)
        guard case .invalidated = result else {
            return XCTFail("Invalidation must fence a preflight result that has already resumed")
        }
        XCTAssertNil(session.reserveForPreflight())
    }

    func testTransactionSessionAuthenticationRefusalAllowsFreshApproval() async throws {
        var preflightCount = 0
        let session = await makeTransactionApprovalSession { transaction, _ in
            let source = PopupPreflightSource()
            preflightCount += 1
            source.resolve(.safe(popupTransactionEstimate()))
            return try await source.value(cancellation: nil)
        }
        let firstToken = try XCTUnwrap(session.reserveForPreflight())
        XCTAssertTrue(session.releaseReservation(firstToken))
        XCTAssertFalse(session.releaseReservation(firstToken))
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(session.snapshot.phase, .ready)
        XCTAssertTrue(session.snapshot.canApprove)
        let nextToken = try XCTUnwrap(session.reserveForPreflight())
        let retried = await session.preflight(nextToken)
        guard case .approved = retried else { return XCTFail("Expected approval") }
        XCTAssertEqual(preflightCount, 1)
    }

    func testTransactionSessionPreflightNoticesRemainPresentable() async throws {
        let cases: [(
            TransactionReviewNotice,
            (TransactionDraft, GasEstimate) -> TransactionFeePreflightResult
        )] = [
            (.feesUpdated, { .walletManagedUpdated(.init(preparedFee: $0.preparedFee!, provenance: $0.feeProvenance), $1) }),
            (.unsafeFees, { .userControlledUnsafe($1) }),
            (.feesUnavailable, { .unavailable($1) }),
        ]
        for (kind, makeResult) in cases {
            let session = await makeTransactionApprovalSession { transaction, _ in
                let source = PopupPreflightSource()
                source.resolve(makeResult(transaction, popupTransactionEstimate()))
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
            let token = try XCTUnwrap(session.reserveForPreflight())
            let result = await session.preflight(token)
            guard case .reviewRequired = result else { return XCTFail("Expected review") }
            XCTAssertEqual(session.snapshot.notice, kind)
            XCTAssertFalse(session.snapshot.notice?.title.isEmpty ?? true)
            XCTAssertNotEqual(session.snapshot.phase, .finished)
        }
    }

    func testTransactionSessionInvalidationRejectsLateAuthentication() async throws {
        var preflightCount = 0
        let session = await makeTransactionApprovalSession { _, _ in
            let source = PopupPreflightSource()
            preflightCount += 1
            return try await source.value(cancellation: nil)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        session.invalidate()
        session.invalidate()
        let result = await session.preflight(token)
        guard case .invalidated = result else { return XCTFail("Expected invalidation") }
        XCTAssertNil(session.reserveForPreflight())
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(session.snapshot.phase, .finished)
    }

    func testTransactionSessionInvalidationSettlesPreflightAndIgnoresLateResults()
        async throws {
        let cancellation = PopupCancellationRecorder()
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        let session = await makeTransactionApprovalSession { _, _ in
            let source = PopupPreflightSource()
            preflightCompletion = source.resolve
            return try await source.value(cancellation: cancellation)
        }
        let token = try XCTUnwrap(session.reserveForPreflight())
        var approvalCompleted = false
        let approvalTask = Task { @MainActor in
            let result = await session.preflight(token)
            approvalCompleted = true
            return result
        }
        try await waitForCondition { preflightCompletion != nil }
        session.invalidate()
        session.invalidate()
        try await waitForCondition { approvalCompleted }
        guard case .invalidated = await approvalTask.value else { return XCTFail("Expected invalidation") }
        XCTAssertTrue(cancellation.isCancelled)
        preflightCompletion?(.safe(popupTransactionEstimate()))
        preflightCompletion?(.unavailable(popupTransactionEstimate()))
        XCTAssertEqual(session.snapshot.phase, .finished)
        XCTAssertNil(session.snapshot.notice)
        XCTAssertFalse(session.snapshot.canApprove)
    }

    private func settleTransactionPreparation(_ session: PopupTransactionSession) async {
        guard session.snapshot.phase == .preparing else { return }
        let finished = expectation(description: "transaction preparation completed")
        let previous = session.onChange
        var fulfilled = false
        session.onChange = {
            previous()
            if session.snapshot.phase != .preparing, !fulfilled {
                fulfilled = true
                finished.fulfill()
            }
        }
        defer { session.onChange = previous }
        await fulfillment(of: [finished], timeout: 2)
    }

    private func makeTransactionApprovalSession(
        transaction: TransactionDraft = popupReadyTransaction(),
        prepare: @escaping TransactionApprovalOperations.Prepare = { transaction, _, _ in
            let source = PopupPreparationSource()
            source.ready()
            return source.stream
        },
        preflight: @escaping TransactionApprovalOperations.Preflight
    ) async -> PopupTransactionSession {
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: popupTransactionNetwork(),
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            ),
            operations: TransactionApprovalOperations(
                prepare: prepare,
                preflight: preflight
            )
        )
        session.start()
        await settleTransactionPreparation(session)
        return session
    }

    private func popupTransactionDecision(_ transaction: TransactionDraft = popupReadyTransaction()) async throws -> PreflightedTransaction {
        let session = await makeTransactionApprovalSession(transaction: transaction) { _, _ in .safe(popupTransactionEstimate()) }
        defer { session.invalidate() }
        let reservation = try XCTUnwrap(session.reserveForPreflight())
        guard case .approved(let approved) = await session.preflight(reservation) else {
            throw PopupRequestSessionsTestError.expectedApprovedTransaction
        }
        return approved
    }

    func testCancelledTransactionSpeedLeavesFeeAndSelectionUnchanged() async throws {
        let transaction = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        let network = EthereumNetwork(
            chainId: EthereumNetwork.ethMainnetChainId,
            name: "Ethereum",
            symbol: "ETH",
            nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
            isTestnet: false,
            mightShowPrice: true,
            explorer: nil
        )
        let action = SendTransactionAction(
            transaction: transaction,
            resolvedNetwork: ResolvedEthereumNetwork(
                network: network,
                source: .custom
            ),
            walletId: "wallet",
            account: popupTestAccount()
        )
        var preparationCount = 0
        let operations = TransactionApprovalOperations(
            prepare: { _, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let session = PopupTransactionSession(
            action: action,
            operations: operations
        )
        session.start()
        let fee = session.snapshot.transaction.preparedFee
        let position = session.snapshot.gasSliderPosition
        let payloadData = try JSONSerialization.data(withJSONObject: [
            "interaction": "cancelled",
            "value": 200,
        ])
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: payloadData
        )

        session.setSpeed(payload)

        XCTAssertEqual(session.snapshot.transaction.preparedFee, fee)
        XCTAssertEqual(
            session.snapshot.gasSliderPosition,
            position
        )
        XCTAssertEqual(preparationCount, 1)
    }

    func testUnchangedPopupSpeedPreservesManualFeeCapAndReview() async throws {
        let fee = PreparedTransactionFee.eip1559(maxPriorityFeePerGas: 2_000_000_000, maxFeePerGas: 25_000_000_000)
        let transaction = TransactionDraft(
            from: popupTestAccount().address, to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0", gas: "0x5208", value: "0x0", data: "0x", preparedFee: fee, feeSource: .manual,
            currentBaseFeePerGas: 20_000_000_000
        )
        let session = await makeTransactionApprovalSession(transaction: transaction) { _, _ in .safe(popupTransactionEstimate()) }
        defer { session.invalidate() }
        let original = session.snapshot
        XCTAssertEqual(original.gasSliderPosition, 100)
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: JSONSerialization.data(withJSONObject: ["interaction": "ended", "value": original.gasSliderPosition])
        )

        session.setSpeed(payload)

        XCTAssertEqual(session.snapshot.transaction.preparedFee, fee)
        XCTAssertEqual(session.snapshot.transaction.feeProvenance, transaction.feeProvenance)
        XCTAssertEqual(session.snapshot.attemptID, original.attemptID)
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testCompletedPopupSpeedChangePublishesConsistentSelectionAndPreparesOnce() async throws {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0", gas: "0x5208", value: "0x0", data: "0x",
            feeIntent: .eip1559(maxPriorityFeePerGas: 100, maxFeePerGas: 300),
            preparedFee: .eip1559(maxPriorityFeePerGas: 100, maxFeePerGas: 300),
            feeSource: .automatic,
            currentBaseFeePerGas: 100
        )
        let estimate = GasEstimate(
            info: .init(recommendedPriorityFee: 100, highPriorityFee: 200),
            nextBaseFee: 100, currentBaseFee: 100,
            support: .eip1559, endpointChainID: 10
        )
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.estimate(estimate)
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let selectedPosition = 137.5
        var observedPositions = [Double]()
        session.onChange = { [weak session] in
            guard let session else { return }
            if session.snapshot.transaction.speedPriorityFeeSource == .slider {
                observedPositions.append(session.snapshot.gasSliderPosition)
            }
        }
        let payload = try JSONDecoder().decode(
            InternalSafariRequest.TransactionSpeedPayload.self,
            from: JSONSerialization.data(withJSONObject: [
                "interaction": "ended", "value": selectedPosition,
            ])
        )

        session.setSpeed(payload)
        await settleTransactionPreparation(session)

        XCTAssertEqual(preparationCount, 2)
        XCTAssertEqual(session.snapshot.phase, .ready)
        XCTAssertEqual(session.snapshot.transaction.speedPriorityFeeSource, .slider)
        XCTAssertFalse(observedPositions.isEmpty)
        XCTAssertTrue(observedPositions.allSatisfy { $0 == selectedPosition })
        XCTAssertEqual(session.snapshot.gasSliderPosition, selectedPosition)
    }

    func testPriorityFeeEditPreservesUntouchedFeeCapProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp] {
            let session = await makeFeeEditingSession(provenance: .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            ))

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "0",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.00000015",
                    maxFeePerGasGwei: "0.0000003"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.preparedFee, .eip1559(
                maxPriorityFeePerGas: 150,
                maxFeePerGas: 300
            ))
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                maxPriorityFeePerGas: .manual,
                maxFeePerGas: source
            ))
        }
    }

    func testFeeCapEditPreservesUntouchedPriorityFeeProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp] {
            let session = await makeFeeEditingSession(provenance: .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            ))

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "0",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.0000001",
                    maxFeePerGasGwei: "0.0000004"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.preparedFee, .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 400
            ))
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                maxPriorityFeePerGas: source,
                maxFeePerGas: .manual
            ))
        }
    }

    func testCustomFeeEditReplacesSliderProvenanceForBothFields() async {
        let provenances = [
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .slider,
                maxFeePerGas: .slider
            ),
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .slider,
                maxFeePerGas: .automatic
            ),
            TransactionFeeProvenance(
                maxPriorityFeePerGas: .automatic,
                maxFeePerGas: .slider
            ),
        ]
        for provenance in provenances {
            for changesPriority in [true, false] {
                let session = await makeFeeEditingSession(provenance: provenance)

                XCTAssertTrue(session.applyEdits(
                    .custom(.init(
                        nonce: "0",
                        gasPriceGwei: nil,
                        maxPriorityFeePerGasGwei: changesPriority
                            ? "0.00000015" : "0.0000001",
                        maxFeePerGasGwei: changesPriority
                            ? "0.0000003" : "0.0000004"
                    )),
                    chain: popupTransactionNetwork()
                ))

                XCTAssertEqual(session.snapshot.transaction.feeProvenance, .init(
                    maxPriorityFeePerGas: .manual,
                    maxFeePerGas: .manual
                ))
            }
        }
    }

    func testNonceOnlyEditPreservesFeeProvenance() async {
        for source in [TransactionFeeSource.automatic, .dapp, .slider] {
            let provenance = TransactionFeeProvenance(
                maxPriorityFeePerGas: source,
                maxFeePerGas: source
            )
            let session = await makeFeeEditingSession(provenance: provenance)

            XCTAssertTrue(session.applyEdits(
                .custom(.init(
                    nonce: "1",
                    gasPriceGwei: nil,
                    maxPriorityFeePerGasGwei: "0.0000001",
                    maxFeePerGasGwei: "0.0000003"
                )),
                chain: popupTransactionNetwork()
            ))

            XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "1")
            XCTAssertEqual(session.snapshot.transaction.feeProvenance, provenance)
        }
    }

    func testNonceOnlyEditKeepsFailedTransactionUnapprovable() async {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic
        )
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { _, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.fail(.gasPriceUnavailable)
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()
                XCTFail("An invalid fee must not reach preflight")
                return try await source.value(cancellation: nil)
            }
        )

        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: "1",
                gasPriceGwei: "",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))

        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "1")
        XCTAssertNil(session.snapshot.transaction.preparedFee)
        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertFalse(session.snapshot.canApprove)
        XCTAssertEqual(preparationCount, 2)
    }

    func testSuggestedEditRestoresNonceAndOwnershipOfUnchangedFee() async {
        var transaction = popupReadyTransaction()
        transaction.setSuggestedNonce("0x0")
        transaction.replacePreparedFee(
            .legacy(gasPrice: 10),
            provenance: .init(gasPrice: .manual)
        )
        let pendingNonce = LockedTestValue<String?>(nil)
        let session = await makeTransactionApprovalSession(
            transaction: transaction,
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                if transaction.nonce == nil {
                    guard let pendingNonce = pendingNonce.value else {
                        source.fail(.nonceUnavailable)
                        return source.stream
                    }
                    source.yield(.nonce(pendingNonce))
                }
                source.estimate(popupTransactionEstimate())
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: "7",
                gasPriceGwei: "0.00000001",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .manual)
        XCTAssertFalse(session.snapshot.transaction.nonceIsAutomatic)

        await settleTransactionPreparation(session)
        XCTAssertTrue(session.applyEdits(.suggested, chain: popupTransactionNetwork()))
        await settleTransactionPreparation(session)

        XCTAssertEqual(session.snapshot.transaction.manualNonceDecimalString, "7")
        XCTAssertEqual(session.snapshot.transaction.preparedFee, .legacy(gasPrice: 10))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .automatic)
        XCTAssertEqual(session.snapshot.suggestedNonce, "0")
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: popupTransactionNetwork()))
        XCTAssertNil(session.snapshot.suggestedNonce)
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertNil(session.snapshot.transaction.nonce)
        XCTAssertNil(session.snapshot.suggestedNonce)
        pendingNonce.value = "0x8"
        XCTAssertTrue(session.retryPreparation())
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        for nonce: String? in [nil, "8"] {
            XCTAssertTrue(session.applyEdits(
                .custom(.init(nonce: nonce, gasPriceGwei: "0.00000002", maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)),
                chain: popupTransactionNetwork()))
            await settleTransactionPreparation(session)
            XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
            XCTAssertEqual(session.snapshot.transaction.nonceIsAutomatic, nonce == nil)
        }
    }

    func testSuggestedFeesPreserveManualNonceAfterFailedLookup() async {
        var transaction = popupReadyTransaction()
        transaction.nonce = nil
        let pendingNonce = LockedTestValue<String?>(nil)
        let session = await makeTransactionApprovalSession(transaction: transaction, prepare: { current, _, _ in
            let source = PopupPreparationSource()
            source.estimate(popupTransactionEstimate())
            if current.nonce == nil {
                guard let pendingNonce = pendingNonce.value else {
                    source.fail(.nonceUnavailable)
                    return source.stream
                }
                source.yield(.nonce(pendingNonce))
            }
            source.ready()
            return source.stream
        }, preflight: { _, _ in .safe(popupTransactionEstimate()) })
        XCTAssertEqual(session.snapshot.phase, .failed)
        let network = popupTransactionNetwork()
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: "7", gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: network))
        await settleTransactionPreparation(session)
        XCTAssertNil(session.snapshot.suggestedNonce)
        XCTAssertTrue(session.applyEdits(.suggested, chain: network))
        await settleTransactionPreparation(session)
        XCTAssertTrue(session.snapshot.canApprove)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "7")
        XCTAssertFalse(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertTrue(session.snapshot.canResetNonce)

        pendingNonce.value = "0x8"
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: network))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.decimalNonceString, "8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertFalse(session.snapshot.canResetNonce)
    }

    func testLiveReviewCanResetManualNonceAfterAutomaticGasEstimationFails() async {
        var transaction = popupReadyTransaction()
        transaction.nonce = nil
        transaction.gas = nil
        let pendingNonce = LockedTestValue("0x5")
        let gasFails = LockedTestValue(true)
        var fetchedNonces = [String]()
        let session = await makeTransactionApprovalSession(transaction: transaction, prepare: { current, _, _ in
            let source = PopupPreparationSource()
            source.estimate(popupTransactionEstimate())
            if current.nonce == nil {
                let nonce = pendingNonce.value
                fetchedNonces.append(nonce)
                source.yield(.nonce(nonce))
            }
            if gasFails.value { source.fail(.gasEstimationFailed) }
            else {
                source.yield(.gasLimit("0x5208"))
                source.ready()
            }
            return source.stream
        }, preflight: { _, _ in
            XCTFail("Reset must return to review before approval")
            return .safe(popupTransactionEstimate())
        })
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.gasEstimationFailed))
        XCTAssertNil(session.snapshot.suggestedNonce)
        gasFails.value = false
        let chain = popupTransactionNetwork()
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: "7", gasPriceGwei: "0.00000001",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.manualNonceDecimalString, "7")
        XCTAssertTrue(session.snapshot.canResetNonce)
        pendingNonce.value = "0x9"
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(fetchedNonces, ["0x5", "0x9"])
        XCTAssertEqual(session.snapshot.suggestedNonce, "9")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testResetRestoredReplacementFetchesPendingNonceAfterGasEstimationFails() async {
        var pinned = popupReadyTransaction()
        pinned.nonce = "0x7"
        let chain = popupTransactionNetwork()
        let action = SendTransactionAction(transaction: pinned, resolvedNetwork: .init(network: chain, source: .custom),
            walletId: "wallet", account: popupTestAccount())
        var preparedNonces: [String?] = []
        let lookupFails = LockedTestValue(true)
        let session = PopupTransactionSession(action: action, operations: .init(prepare: { transaction, forceGasCheck, _ in
            XCTAssertTrue(forceGasCheck)
            let source = PopupPreparationSource()
            preparedNonces.append(transaction.nonce)
            if transaction.nonce != nil { source.fail(.gasEstimationFailed) }
            else if lookupFails.value { source.fail(.nonceUnavailable) }
            else {
                source.yield(.nonce("0x8"))
                source.yield(.gasLimit("0x5208"))
                source.ready()
            }
            return source.stream
        }, preflight: { _, _ in
            XCTFail("Reset must not initiate approval")
            return .safe(popupTransactionEstimate())
        }))
        session.start(forceGasCheck: true)
        await settleTransactionPreparation(session)
        XCTAssertTrue(session.snapshot.canResetNonce)
        XCTAssertNil(session.snapshot.latestWalletSuggestedFee)
        XCTAssertNil(session.snapshot.suggestedNonce)
        XCTAssertTrue(session.applyEdits(.custom(.init(nonce: nil, gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil)), chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.transaction.nonce, "0x7")
        XCTAssertTrue(session.applyEdits(.resetNonce, chain: chain))
        await settleTransactionPreparation(session)
        XCTAssertEqual(session.snapshot.notice, .preparationFailed(.nonceUnavailable))
        XCTAssertEqual(session.snapshot.transaction.preparedFee, .legacy(gasPrice: 20))
        XCTAssertEqual(session.snapshot.transaction.feeProvenance.gasPrice, .manual)
        XCTAssertNil(session.snapshot.transaction.nonce)
        XCTAssertFalse(session.snapshot.canApprove)
        lookupFails.value = false
        XCTAssertTrue(session.retryPreparation())
        await settleTransactionPreparation(session)
        XCTAssertEqual(preparedNonces, ["0x7", "0x7", nil, nil])
        XCTAssertEqual(session.snapshot.transaction.nonce, "0x8")
        XCTAssertTrue(session.snapshot.transaction.nonceIsAutomatic)
        XCTAssertEqual(session.snapshot.suggestedNonce, "8")
        XCTAssertTrue(session.snapshot.canApprove)
    }

    func testInvalidCustomFeeDoesNotApplyNonceAndNoOpDoesNotRestartPreparation() async {
        var preparationCount = 0
        let session = await makeTransactionApprovalSession(
            prepare: { transaction, _, _ in
                let source = PopupPreparationSource()
                preparationCount += 1
                source.ready()
                return source.stream
            },
            preflight: { _, _ in
                let source = PopupPreflightSource()

                return try await source.value(cancellation: nil)
            }
        )
        let original = session.snapshot.transaction

        XCTAssertFalse(session.applyEdits(
            .custom(.init(
                nonce: "1",
                gasPriceGwei: "invalid",
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))
        XCTAssertTrue(session.applyEdits(
            .custom(.init(
                nonce: nil,
                gasPriceGwei: original.editableFields.gasPriceGwei,
                maxPriorityFeePerGasGwei: nil,
                maxFeePerGasGwei: nil
            )),
            chain: popupTransactionNetwork()
        ))

        XCTAssertEqual(session.snapshot.transaction.id, original.id)
        XCTAssertEqual(session.snapshot.transaction.nonce, original.nonce)
        XCTAssertEqual(preparationCount, 1)
    }

    private func makeFeeEditingSession(
        provenance: TransactionFeeProvenance
    ) async -> PopupTransactionSession {
        let transaction = TransactionDraft(
            from: popupTestAccount().address,
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x0",
            gas: "0x5208",
            value: "0x0",
            data: "0x",
            feeIntent: .automatic,
            preparedFee: .eip1559(
                maxPriorityFeePerGas: 100,
                maxFeePerGas: 300
            ),
            feeProvenance: provenance,
            currentBaseFeePerGas: 100
        )
        let session = PopupTransactionSession(
            action: SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: ResolvedEthereumNetwork(
                    network: popupTransactionNetwork(),
                    source: .custom
                ),
                walletId: "wallet",
                account: popupTestAccount()
            ),
            operations: TransactionApprovalOperations(
                prepare: { transaction, _, _ in
                    let source = PopupPreparationSource()
                    source.ready()
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()

                    return try await source.value(cancellation: nil)
                }
            )
        )
        session.start()
        await settleTransactionPreparation(session)
        return session
    }

    private func makeSession() throws -> PopupRequestSession {
        let fixture = try ApprovedExecutionTestFixture()
        let snapshot = try fixture.enqueue(
            id: 42, name: "switchAccount", provider: .unknown,
            body: [:]
        )
        return PopupRequestSession(intent: try reviewIntentForTesting(
            binding: XCTUnwrap(snapshot.requestBinding),
            action: .switchAccount(SelectAccountAction(
                coinType: nil,
                selectedAccounts: [],
                initiallyConnectedProviders: [],
                network: nil
            ))
        ), transactionApprovalOperations: unusedPopupTransactionOperations())
    }
}

@MainActor
extension PopupRequestSessionsTests {

    func testPendingResponseIsFIFO() async throws {
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try makeStore(clock: { receivedAt })
        let first = try await enqueue(popupSnapshot(
            id: 1,
            createdAt: receivedAt,
            provider: .ethereum
        ), in: store)
        let second = try await enqueue(popupSnapshot(id: 2, createdAt: receivedAt, provider: .unknown), in: store)
        XCTAssertEqual(first.createdAt, second.createdAt)
        XCTAssertLessThan(first.sequence, second.sequence)
        let controller = popupController(store: store)
        let request = try popupCommand(subject: "getPendingRequests", id: 99)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let current = try XCTUnwrap(response["currentRequest"] as? [String: Any])
        XCTAssertEqual(response["pendingCount"] as? Int, 2)
        XCTAssertEqual(response["currentReviewPending"] as? Bool, false)
        XCTAssertEqual(Set(current.keys), ["id", "requestToken", "configurationKey"])
        XCTAssertEqual(current["id"] as? Int, first.handle.id)
        XCTAssertEqual(current["configurationKey"] as? String, first.configurationKey)
        XCTAssertEqual(current["requestToken"] as? String, first.handle.requestToken)
        XCTAssertNil(try JSONSerialization.data(withJSONObject: response.json).range(of: Data(second.handle.requestToken.utf8)))

        let tracking = try popupCommand(subject: "getPendingRequests", id: 99,
            payload: ["id": second.handle.id, "requestToken": second.handle.requestToken])
        let retained = await controller.dispatchJSON(request: tracking, profileIdentifier: nil)
        XCTAssertEqual(retained["currentReviewPending"] as? Bool, true)
        XCTAssertEqual(retained["pendingCount"] as? Int, 2)
        XCTAssertNil(retained["currentRequest"])

        let mismatch = try popupCommand(subject: "getPendingRequests", id: 99,
            payload: ["id": second.handle.id, "requestToken": first.handle.requestToken])
        let replaced = await controller.dispatchJSON(request: mismatch, profileIdentifier: nil)
        XCTAssertEqual(replaced["currentReviewPending"] as? Bool, false)
        XCTAssertEqual((replaced["currentRequest"] as? [String: Any])?["id"] as? Int, first.handle.id)

        let other = await controller.dispatchJSON(request: tracking, profileIdentifier: UUID())
        XCTAssertEqual(other["currentReviewPending"] as? Bool, false)
        XCTAssertEqual(other["pendingCount"] as? Int, 0)
        XCTAssertNil(other["currentRequest"])
    }

    func testPendingResponseCarriesCompletedIdentitiesBeforeQueuedRequests() async throws {
        let store = try makeStore()
        let completed = try await enqueue(popupSnapshot(
            id: 10,
            createdAt: Date(timeIntervalSince1970: 1),
            provider: .ethereum,
            revisions: popupRevisions(ethereum: 2, solana: 3)
        ), in: store)
        let completedResult = await store.bridge.reject(handle: completed.handle)
        XCTAssertEqual(completedResult, .persisted)
        let pending = try await enqueue(popupSnapshot(
            id: 11,
            createdAt: Date(timeIntervalSince1970: 2),
            provider: .solana
        ), in: store)
        let controller = popupController(store: store)
        let request = try popupCommand(subject: "getPendingRequests", id: 99)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let current = try XCTUnwrap(response["currentRequest"] as? [String: Any])
        let completedResponses = try XCTUnwrap(
            response["completedResponses"] as? [[String: Any]]
        )
        XCTAssertEqual(current["id"] as? Int, pending.handle.id)
        XCTAssertEqual(completedResponses.count, 1)
        XCTAssertEqual(completedResponses[0]["id"] as? Int, completed.handle.id)
        XCTAssertEqual(Set(completedResponses[0].keys), ["id", "requestToken", "configurationKey"])
        XCTAssertEqual(
            completedResponses[0]["configurationKey"] as? String,
            completed.configurationKey
        )
        XCTAssertEqual(
            completedResponses[0]["requestToken"] as? String,
            completed.handle.requestToken
        )
        XCTAssertNil(completedResponses[0]["revisions"])
    }

    func testPartialQueuePreservesAppliedTransactionEditsWhileAnotherRequestIsRejected() async throws {
        let store = try makeStore()
        let transaction = try await enqueue(popupSnapshot(id: 12, provider: .ethereum, method: "signTransaction"), in: store)
        let other = try await enqueue(popupSnapshot(id: 13, provider: .solana), in: store)
        let nonceIndexUnavailable = LockedTestValue(false)
        let bridge = await store.makeObserverBridge { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                if nonceIndexUnavailable.value, url.lastPathComponent == "ethereum-nonce-reservations.state" { return .unavailable }
                return read(url, limit)
            }
        }
        let controller = makePopupSessionsForTesting(store: bridge, walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false, executionEnvironment: popupExecutionEnvironment(
                requestProcessor: CompactPopupProcessor { _ in .approval(popupTransactionAction()) }))
        let token = try await materializeToken(controller: controller, snapshot: transaction)
        let edited = try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "applyTransactionEdits", id: transaction.handle.id, requestToken: transaction.handle.requestToken,
            reviewToken: token, payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.000000025"]
        ), profileIdentifier: nil)
        XCTAssertEqual(edited["status"] as? String, "ok")

        let read = try popupCommand(subject: "getApprovalState", id: transaction.handle.id, requestToken: transaction.handle.requestToken)
        nonceIndexUnavailable.value = true
        let queue = await controller.dispatchJSON(request: try popupCommand(subject: "getPendingRequests", id: 99), profileIdentifier: nil)
        let current = try XCTUnwrap(queue["currentRequest"] as? [String: Any])
        XCTAssertEqual(current["requestToken"] as? String, other.handle.requestToken)
        let deferred = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(deferred["status"] as? String, "unavailable")
        let rejected = await controller.dispatchJSON(request: try popupCommand(subject: "rejectRequest",
            id: other.handle.id, requestToken: other.handle.requestToken), profileIdentifier: nil)
        XCTAssertEqual(rejected["status"] as? String, "ok")

        nonceIndexUnavailable.value = false
        let restored = try await controller.dispatchPreparedJSON(request: read, profileIdentifier: nil)
        let review = try XCTUnwrap(restored["review"] as? [String: Any])
        XCTAssertEqual(review["manualNonce"] as? String, "7")
        XCTAssertEqual((review["editor"] as? [String: Any])?["gasPriceGwei"] as? String, "0.000000025")
    }

    func testUnavailableCatalogAllowsRetryAndRejection() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 20, provider: .ethereum, method: "requestAccounts"), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { nil }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: 20,
            requestToken: snapshot.handle.requestToken
        )

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(Set(response.json.keys), ["id", "state", "actions", "error", "status"])
        XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"])
        XCTAssertEqual(response["error"] as? String, Strings.secureApprovalSetupRequired)
        XCTAssertEqual(response["state"] as? String, "error")
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
        XCTAssertNil(response["canReject"])

        let retry = await controller.dispatchJSON(
            request: try popupCommand(
                subject: "retryApproval",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ),
            profileIdentifier: nil
        )
        XCTAssertEqual(retry["actions"] as? [String], ["retry", "reject"])

        let rejected = await controller.dispatchJSON(
            request: try popupCommand(
                subject: "rejectRequest",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ),
            profileIdentifier: nil
        )
        XCTAssertEqual(rejected["status"] as? String, "ok")
        XCTAssertEqual(rejected["state"] as? String, "missing")
        let events = await store.events()
        XCTAssertEqual(events, ["reject"])
    }

    func testChangedChainSwitchMaterializesImmediateResponseFromCatalog() async throws {
        let store = try makeStore()
        try await store.establishGrant(
            popupTestAccountDescriptor(), configurationKey: "https://wallet.example", profileIdentifier: nil
        )
        let snapshot = try await enqueue(popupSwitchSnapshot(
            id: 24, address: popupTestAccount().address, requestedChainId: "0xa"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var catalogReads = 0
        var preparations = 0
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: CompactPopupAccessProcessor { request, access in
                preparations += 1
                XCTAssertEqual(access.identity, catalog.identity)
                return .immediate(.ethereumChain("0xa"))
            },
            reviewCatalog: {
                catalogReads += 1
                return catalog
            }
        )
        let disposition = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(disposition, .responseReady)
        XCTAssertEqual(catalogReads, 1)
        XCTAssertEqual(preparations, 1)
        let loadCount = await store.loadCount()
        XCTAssertEqual(loadCount, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["complete"])
    }

    func testAccountSelectionAcknowledgesAdmissionBeforePopupRetriesSavedNetwork() async throws {
        var definition = popupTestNetwork()
        definition.chainId = "0x1"
        let route = try XCTUnwrap(CustomNetworkSnapshot(records: [definition]).entriesByChainId[1]?.resolvedNetwork)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        for provider in [InpageProvider.ethereum, .unknown] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 822, provider: provider), in: store)
            let resolution = Mutex<ApprovalNetworkResolution>(.unavailable)
            let processor = requestProcessorForTesting(ethereumNetworkResolver: { chainID in
                XCTAssertEqual(chainID, route.network.chainId)
                return resolution.withLock { $0 }
            })
            let admission = DappRequestAdmission(store: store, requestProcessor: processor, reviewCatalog: {
                XCTFail("Account selection must wait for review before loading the catalog")
                return catalog
            })
            let disposition = await admission.materialize(handle: snapshot.handle)
            XCTAssertEqual(disposition, .approvalRequired)

            let controller = makePopupSessionsForTesting(
                store: store, walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }),
                loadsTransactionContext: false,
                loadNetworkCatalog: { .init(networks: [route.network], customNetworkIDs: [route.network.chainId]) },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
            )
            let failed = await controller.dispatchJSON(request: try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id, requestToken: snapshot.handle.requestToken
            ), profileIdentifier: nil)
            XCTAssertEqual(failed["state"] as? String, "error")
            XCTAssertEqual(failed["actions"] as? [String], ["retry", "reject"])
            XCTAssertNil(failed["review"])
            let pending = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(pending.phase, .queued)

            resolution.withLock { $0 = .resolved(route) }
            let retried = try await retryApproval(controller: controller, snapshot: snapshot)
            let review = try XCTUnwrap(retried["review"] as? [String: Any])
            let networks = try XCTUnwrap(review["networks"] as? [[String: Any]])
            XCTAssertEqual(networks.first?["chainId"] as? String, definition.chainId)
            XCTAssertEqual(networks.first?["isSelected"] as? Bool, true)
        }
    }

    func testExistingEthereumGrantAnswersAdmissionWithoutReview() async throws {
        let store = try makeStore()
        let account = popupTestAccountDescriptor()
        try await store.establishGrant(account, configurationKey: "https://wallet.example", profileIdentifier: nil)
        let snapshot = try await enqueue(popupSnapshot(id: 823, provider: .ethereum), in: store)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in
            XCTFail("An existing grant must not resolve the saved network")
            return .unavailable
        })
        let admission = DappRequestAdmission(store: store, requestProcessor: processor, reviewCatalog: {
            XCTFail("An existing grant must not load the wallet catalog")
            return nil
        })
        let disposition = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(disposition, .responseReady)
        let response = await store.response(handle: snapshot.handle)
        XCTAssertEqual(response?["result"] as? [String], [account.normalizedAddress])
    }

    func testCatalogPreparationFailuresPreserveAdmissionAndPopupRecovery() async throws {
        let cases: [(name: String, catalogAvailable: Bool, walletIndependent: Bool,
                     next: UnboundDappRequestPreparation, disposition: DappAdmissionDisposition)] = [
            ("missing catalog", false, false, .needsCatalog, .approvalRequired),
            ("repeated catalog requirement", true, false, .needsCatalog, .approvalRequired),
            ("unavailable after catalog", true, false, .unavailable, .unavailable),
            ("unavailable without catalog", true, true, .unavailable, .unavailable),
        ]
        for testCase in cases {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 820, provider: .ethereum, method: "signPersonalMessage"), in: store)
            let catalog = testCase.catalogAvailable ? WalletReviewCatalog(account: popupTestAccount()) : nil
            var catalogReads = 0
            var preparations = 0
            let processor = CompactPopupProcessor(walletIndependent: testCase.walletIndependent) { _ in
                preparations += 1
                return testCase.next
            }
            let admission = DappRequestAdmission(
                store: store,
                requestProcessor: processor,
                reviewCatalog: {
                    catalogReads += 1
                    return catalog
                }
            )
            let disposition = await admission.materialize(handle: snapshot.handle)
            XCTAssertEqual(disposition, testCase.disposition, testCase.name)

            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                    catalogReads += 1
                    return catalog
                }),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor)
            )
            let response = await controller.dispatchJSON(request: try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ), profileIdentifier: nil)

            XCTAssertEqual(response["state"] as? String, "error", testCase.name)
            XCTAssertEqual(response["error"] as? String,
                           testCase.catalogAvailable ? Strings.failedToLoad : Strings.secureApprovalSetupRequired,
                           testCase.name)
            XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"], testCase.name)
            XCTAssertNil(response["review"], testCase.name)
            XCTAssertEqual(catalogReads, testCase.walletIndependent ? 0 : (testCase.catalogAvailable ? 3 : 2), testCase.name)
            XCTAssertEqual(preparations, testCase.catalogAvailable ? 2 : 0, testCase.name)
            let events = await store.events()
            XCTAssertTrue(events.isEmpty, testCase.name)
            let retained = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(retained.phase, .queued, testCase.name)
        }
    }

    func testEmptyReviewCatalogIsRetainedForSubsequentAvailabilityChecks() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 821, provider: .ethereum), in: store)
        var catalog: WalletReviewCatalog? = WalletReviewCatalog(accounts: [])
        var catalogReads = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: {
                catalogReads += 1
                return catalog
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: requestProcessorForTesting())
        )
        let request = try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let review = await controller.dispatchJSON(request: request, profileIdentifier: nil)
        XCTAssertEqual(review["state"] as? String, "review")
        XCTAssertNotNil((review["review"] as? [String: Any])?["reviewToken"])

        catalog = nil
        let unavailable = await controller.dispatchJSON(request: request, profileIdentifier: nil)
        XCTAssertEqual(unavailable["state"] as? String, "error")
        XCTAssertEqual(unavailable["error"] as? String, Strings.secureApprovalSetupRequired)
        XCTAssertNil(unavailable["review"])
        XCTAssertEqual(catalogReads, 4)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testUnknownNonemptySwitchPersistsWithoutReadingCatalog() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSwitchSnapshot(
            id: 26,
            address: "0x0000000000000000000000000000000000000001",
            requestedChainId: "0x7fffffffffffffff"
        ), in: store)
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: requestProcessorForTesting(ethereumNetworkResolver: { _ in .missing }),
            reviewCatalog: {
                XCTFail("Wallet-independent rejection must not read the catalog")
                return nil
            }
        )
        let disposition = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(disposition, .responseReady)
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)
        XCTAssertEqual(errorCode, 4902)
    }

    func testReceiptOwnedReplaySkipsWalletMaterialization() async throws {
        let nonce = NativeDeliveryNonce(value: UUID())
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: nonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        )
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 30,
            provider: .ethereum,
            nativeDeliveryReceipt: receipt
        ), in: store)
        var preparations = 0
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: CompactPopupProcessor { request in
                preparations += 1
                return .immediate(.failure(.internalError))
            },
            reviewCatalog: {
                XCTFail("Receipt-owned work must not read the catalog")
                return nil
            }
        )
        let disposition = await admission.materialize(handle: snapshot.handle)

        XCTAssertEqual(disposition, .approvalRequired)
        XCTAssertEqual(preparations, 0)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testWalletDependentAdmissionDefersWithoutCatalogProvider() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 31, provider: .ethereum, method: "signPersonalMessage"), in: store)
        var preparations = 0
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: CompactPopupProcessor { request in
                preparations += 1
                return .immediate(.failure(.internalError))
            }
        )
        let disposition = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(disposition, .approvalRequired)
        XCTAssertEqual(preparations, 0)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testAdmissionDistinguishesUnavailableSigningAccountsFromRemovedAccounts() async throws {
        for provider in [InpageProvider.ethereum, .solana] {
            for removed in [false, true] {
                let store = try makeStore()
                let snapshot = try await enqueue(popupSnapshot(
                    id: 819, provider: provider,
                    method: provider == .ethereum ? "signPersonalMessage" : "signMessage"
                ), in: store)
                let account = provider == .ethereum ? popupTestAccount() : popupSolanaTestAccount()
                let selected = SpecificWalletAccount(walletId: "wallet", account: account)
                let sibling = SpecificWalletAccount(walletId: "sibling-wallet", account: account)
                let fullCatalog = WalletReviewCatalog(accounts: [selected, sibling])
                var catalog = removed ? WalletReviewCatalog(accounts: [sibling]) : WalletReviewCatalog(
                    identity: fullCatalog.identity, orderedAccounts: [sibling], knownAccounts: fullCatalog.knownAccounts
                )
                let admission = DappRequestAdmission(
                    store: store, requestProcessor: requestProcessorForTesting(), reviewCatalog: { catalog }
                )
                guard case .snapshot(let before) = await store.bridge.configurationSnapshot(
                    configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
                ) else { return XCTFail("Expected the initial grant") }

                let disposition = await admission.materialize(handle: snapshot.handle)
                let response = await store.response(handle: snapshot.handle)
                let retained = try await store.snapshot(handle: snapshot.handle)
                guard case .snapshot(let after) = await store.bridge.configurationSnapshot(
                    configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
                ) else { return XCTFail("Expected readable authority") }
                if removed {
                    XCTAssertEqual(disposition, .responseReady)
                    XCTAssertEqual(retained.phase, .responded)
                    XCTAssertEqual((response?["error"] as? [String: Any])?["code"] as? Int,
                                   provider == .ethereum ? ProviderResponseError.internalErrorCode : 4100)
                    if provider == .solana {
                        XCTAssertNil(after.solanaAccount)
                        XCTAssertGreaterThan(after.version.revisions.solana, before.version.revisions.solana)
                    }
                } else {
                    XCTAssertEqual(disposition, .approvalRequired)
                    XCTAssertEqual(retained.phase, .queued)
                    XCTAssertNil(response)
                    XCTAssertEqual(after.version, before.version)
                    XCTAssertEqual(after.ethereumAccount, before.ethereumAccount)
                    XCTAssertEqual(after.solanaAccount, before.solanaAccount)

                    let replay = await admission.materialize(handle: snapshot.handle)
                    XCTAssertEqual(replay, .approvalRequired)
                    catalog = fullCatalog
                    let recovered = await admission.materialize(handle: snapshot.handle)
                    XCTAssertEqual(recovered, .approvalRequired)
                    let events = await store.events()
                    XCTAssertTrue(events.isEmpty)
                }
            }
        }
    }

    func testWalletDependentImmediateResponseUsesInjectedCatalog() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 27, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var catalogReads = 0
        var preparations = 0
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: CompactPopupProcessor { request in
                preparations += 1
                return .immediate(.failure(.internalError))
            },
            reviewCatalog: {
                catalogReads += 1
                return catalog
            }
        )
        let disposition = await admission.materialize(handle: snapshot.handle)
        XCTAssertEqual(disposition, .responseReady)
        XCTAssertEqual(catalogReads, 1)
        XCTAssertEqual(preparations, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["complete"])
    }

    func testCompletionOwnershipLossToReceiptRequiresApprovalDelivery()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 32, provider: .ethereum, method: "signPersonalMessage"), in: store)
        await store.forceNextCompletionOwnershipLoss(receipt: .init(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        ))
        var preparations = 0
        let admission = DappRequestAdmission(
            store: store,
            requestProcessor: CompactPopupProcessor { request in
                preparations += 1
                return .immediate(.failure(.internalError))
            },
            reviewCatalog: { WalletReviewCatalog(account: popupTestAccount()) }
        )

        let disposition = await admission.materialize(handle: snapshot.handle)

        XCTAssertEqual(disposition, .approvalRequired)
        XCTAssertEqual(preparations, 1)
    }

    func testImmediateResponsePersistenceShowsWorkingUntilReconciled() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 28, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.suspendNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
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

        XCTAssertEqual(Set(state.json.keys), ["id", "state", "actions", "status"])
        XCTAssertEqual(state["id"] as? Int, snapshot.handle.id)
        XCTAssertEqual(state["state"] as? String, "working")
        XCTAssertNil(state["host"])
        XCTAssertEqual(state["actions"] as? [String], [])
        XCTAssertNil(state["review"])

        try await waitForEvent("completeStarted", store: store)
        for subject in ["getApprovalState", "retryApproval"] {
            let request = try popupCommand(
                subject: subject,
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let current = await controller.dispatchJSON(
                request: request, profileIdentifier: nil
            )
            XCTAssertEqual(current["state"] as? String, "working")
            XCTAssertEqual(current["actions"] as? [String], [])
            XCTAssertNil(current["review"])
        }
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased(),
            payload: [:]
        )
        let approval = await controller.dispatchJSON(
            request: approve, profileIdentifier: nil
        )
        XCTAssertEqual(approval["status"] as? String, "ignored")
        XCTAssertEqual(preparations, 1)
        let workingEvents = await store.events()
        XCTAssertEqual(workingEvents, ["completeStarted"])
        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        let pendingRequest = try popupCommand(subject: "getPendingRequests", id: 99)
        let pending = await controller.dispatchJSON(
            request: pendingRequest,
            profileIdentifier: nil
        )
        XCTAssertNil(pending["currentRequest"])
        let completed = try XCTUnwrap(
            pending["completedResponses"] as? [[String: Any]]
        )
        XCTAssertEqual(pending["pendingCount"] as? Int, 0)
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed[0]["id"] as? Int, snapshot.handle.id)
        XCTAssertEqual(
            completed[0]["requestToken"] as? String,
            snapshot.handle.requestToken
        )
        XCTAssertEqual(preparations, 1)
    }

    func testReadsPreserveCachedErrorUntilIdentityBoundRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 481, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    preparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let originalToken = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.forceNextClaimResult(.unavailable)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: originalToken,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: approve, profileIdentifier: nil
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        for _ in 0..<3 {
            let state = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "error")
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
            XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        for (token, profile) in [
            (UUID().uuidString.lowercased(), nil),
            (snapshot.handle.requestToken, UUID()),
        ] {
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id, requestToken: token
            )
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: profile
            )
            XCTAssertEqual(state["state"] as? String, "missing")
            XCTAssertEqual(state["actions"] as? [String], [])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        var restoredToken: String?
        for _ in 0..<2 {
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "review")
            XCTAssertEqual(state["actions"] as? [String], ["approve", "reject"])
            let token = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(token, originalToken)
            if let restoredToken { XCTAssertEqual(token, restoredToken) }
            restoredToken = token
        }
        XCTAssertEqual(preparations, 2)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testImmediatePersistenceFailureRetriesExplicitlyAndDuplicateRetryDoesNotRestartWork()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 482, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        for _ in 0..<3 {
            let state = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "error")
            XCTAssertEqual(state["actions"] as? [String], ["retry"])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 1)
        for (requestToken, profileIdentifier) in [
            (UUID().uuidString.lowercased(), nil),
            (snapshot.handle.requestToken, UUID()),
        ] {
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id, requestToken: requestToken
            )
            let response = await controller.dispatchJSON(
                request: retry,
                profileIdentifier: profileIdentifier
            )
            XCTAssertEqual(response["state"] as? String, "missing")
        }
        XCTAssertEqual(preparations, 1)
        await store.suspendNextCompletion()
        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        for _ in 0..<2 {
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "working")
            XCTAssertEqual(state["actions"] as? [String], [])
            XCTAssertNil(state["review"])
        }
        XCTAssertEqual(preparations, 2)
        try await waitForEvent("completeStarted", store: store)
        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        let completed = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertEqual(preparations, 2)
    }

    func testImmediatePersistenceRetryCanMaterializeAReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 484, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.failNextCompletion()
        var preparations = 0
        var requiresReview = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    if requiresReview {
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        requiresReview = true
        let failed = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(preparations, 1)

        let retry = try popupCommand(
            subject: "retryApproval",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let review = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual(review["state"] as? String, "review")
        XCTAssertEqual(review["actions"] as? [String], ["approve", "reject"])
        let token = try XCTUnwrap((review["review"] as? [String: Any])?["reviewToken"] as? String)
        let repeated = await controller.dispatchJSON(
            request: retry, profileIdentifier: nil
        )
        XCTAssertEqual((repeated["review"] as? [String: Any])?["reviewToken"] as? String, token)
        XCTAssertEqual(preparations, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["completeFailed"])
    }

    func testOldImmediatePersistenceCompletionPreservesReplacementFailure() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 485, provider: .ethereum, method: "addEthereumChain"), in: store)
        await store.suspendNextCompletion()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .immediate(.failure(.userRejected))
                }
            )
        )
        let read = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeStarted", store: store)
        await store.setNativeDeliveryReceipt(.init(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        ), handle: snapshot.handle)
        let nativeOwned = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        XCTAssertEqual(nativeOwned["state"] as? String, "working")
        XCTAssertEqual(preparations, 1)

        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        await store.failNextCompletion()
        _ = await controller.dispatchJSON(
            request: read, profileIdentifier: nil
        )
        try await waitForEvent("completeFailed", store: store)
        XCTAssertEqual(preparations, 2)
        await store.resumeCompletion(result: .ownershipLost)
        try await waitForEvent("completeResumed", store: store)
        for _ in 0..<3 {
            let failed = await controller.dispatchJSON(
                request: read, profileIdentifier: nil
            )
            XCTAssertEqual(failed["state"] as? String, "error")
            XCTAssertEqual(failed["actions"] as? [String], ["retry"])
            XCTAssertEqual(failed["error"] as? String, Strings.failedToLoad)
        }
        XCTAssertEqual(preparations, 2)
    }

    func testOldImmediatePersistenceCompletionPreservesReplacementReview() async throws {
        for result in [
            ExtensionBridge.StoreMutationResult.persisted,
            .ownershipLost,
            .retryablePersistenceFailure,
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 486, provider: .ethereum, method: "addEthereumChain"), in: store)
            await store.suspendNextCompletion()
            var preparations = 0
            var requiresReview = false
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                        preparations += 1
                        if requiresReview {
                            return .approval(.addEthereumChain(AddEthereumChainAction(
                                chainToAdd: popupTestNetwork()
                            )))
                        }
                        return .immediate(.failure(.userRejected))
                    }
                )
            )
            let read = try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            _ = await controller.dispatchJSON(request: read, profileIdentifier: nil)
            try await waitForEvent("completeStarted", store: store)
            await store.setNativeDeliveryReceipt(.init(
                nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                owner: popupNativeDeliveryOwner(runtime: UUID())
            ), handle: snapshot.handle)
            let nativeOwned = await controller.dispatchJSON(request: read, profileIdentifier: nil)
            XCTAssertEqual(nativeOwned["state"] as? String, "working")

            await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
            requiresReview = true
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            XCTAssertEqual(preparations, 2)

            await store.resumeCompletion(result: result)
            try await waitForEvent("completeResumed", store: store)
            for _ in 0..<3 {
                let current = await controller.dispatchJSON(request: read, profileIdentifier: nil)
                XCTAssertEqual(current["state"] as? String, "review")
                XCTAssertEqual(current["actions"] as? [String], ["approve", "reject"])
                XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, token)
                XCTAssertNil(current["error"])
            }
            XCTAssertEqual(preparations, 2)
        }
    }

    func testQueueCleanupPreservesOtherProfileReviewAndImmediatePersistence() async throws {
        let store = try makeStore()
        let review = try await enqueue(popupSnapshot(id: 487, provider: .ethereum, method: "addEthereumChain"), in: store)
        let otherProfile = UUID()
        let immediate = try await enqueue(popupSnapshot(
            id: review.handle.id, profileIdentifier: otherProfile, provider: .ethereum
        ), in: store)
        var reviewPreparations = 0
        var immediatePreparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    if request.name == "requestAccounts" {
                        immediatePreparations += 1
                        return .immediate(.failure(.userRejected))
                    }
                    reviewPreparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let reviewToken = try await materializeToken(controller: controller, snapshot: review)
        await store.suspendNextCompletion()
        let readImmediate = try popupCommand(
            subject: "getApprovalState", id: immediate.handle.id,
            requestToken: immediate.handle.requestToken
        )
        _ = await controller.dispatchJSON(request: readImmediate, profileIdentifier: otherProfile)
        try await waitForEvent("completeStarted", store: store)
        let pending = try popupCommand(subject: "getPendingRequests", id: 99)

        for snapshot in [review, immediate] {
            let queue = await controller.dispatchJSON(
                request: pending, profileIdentifier: snapshot.handle.profileIdentifier
            )
            let current = try XCTUnwrap(queue["currentRequest"] as? [String: Any])
            XCTAssertEqual(queue["pendingCount"] as? Int, 1)
            XCTAssertEqual(current["requestToken"] as? String, snapshot.handle.requestToken)
            let currentReviewToken = try await materializeToken(controller: controller, snapshot: review)
            XCTAssertEqual(currentReviewToken, reviewToken)
            let working = await controller.dispatchJSON(
                request: readImmediate, profileIdentifier: otherProfile
            )
            XCTAssertEqual(working["state"] as? String, "working")
            XCTAssertNil(working["review"])
        }
        XCTAssertEqual(reviewPreparations, 1)
        XCTAssertEqual(immediatePreparations, 1)
        let workingEvents = await store.events()
        XCTAssertEqual(workingEvents, ["completeStarted"])

        await store.resumeCompletion()
        try await waitForEvent("complete", store: store)
        _ = await controller.dispatchJSON(request: pending, profileIdentifier: otherProfile)
        let retainedReviewToken = try await materializeToken(controller: controller, snapshot: review)
        XCTAssertEqual(retainedReviewToken, reviewToken)
        XCTAssertEqual(reviewPreparations, 1)
    }

    func testRetryNeverRematerializesNativeOwnedOrApprovingCachedErrors() async throws {
        for ownership in ["receipt", "nativeClaim", "approving"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 483, provider: .ethereum, method: "addEthereumChain"), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                        preparations += 1
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            await store.forceNextClaimResult(.unavailable)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken,
                reviewToken: token, payload: [:]
            )
            _ = await controller.dispatchJSON(
                request: approve, profileIdentifier: nil
            )
            var nativeClaim: ExtensionBridge.ApprovalClaim?
            defer { nativeClaim?.releaseUnapproved() }
            if ownership == "receipt" {
                await store.setNativeDeliveryReceipt(NativeDeliveryReceipt(
                    nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
                    owner: popupNativeDeliveryOwner(runtime: UUID())
                ), handle: snapshot.handle)
            } else if ownership == "nativeClaim" {
                let authorization = try await store.prepareNativeApproval(handle: snapshot.handle, decision: .addEthereumChain)
                guard case .claimed(let claim) = await store.claimNativeExecution(consent: authorization) else { return XCTFail("Expected native execution claim") }
                nativeClaim = claim
            } else {
                try await store.holdForeignClaim(handle: snapshot.handle)
            }
            let retry = try popupCommand(
                subject: "retryApproval", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )
            let state = await controller.dispatchJSON(
                request: retry, profileIdentifier: nil
            )
            XCTAssertEqual(state["state"] as? String, "working", ownership)
            XCTAssertEqual(state["actions"] as? [String], [], ownership)
            XCTAssertNil(state["review"], ownership)
            XCTAssertEqual(preparations, 1, ownership)
        }
    }

    func testColdControllerShowsWorkingForApprovingSnapshot() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 22, provider: .ethereum, method: "addEthereumChain", phase: .approving), in: store)
        var preparationCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparationCount += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["state"] as? String, "working")
        XCTAssertNil(response["host"])
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
        XCTAssertEqual(preparationCount, 0)
    }

    func testReceiptOwnedApprovalStateInvalidatesCachedReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 31, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparationCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparationCount += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let initial = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let initialToken = try XCTUnwrap((initial["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertEqual(preparationCount, 1)
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        )
        await store.setNativeDeliveryReceipt(receipt, handle: snapshot.handle)

        let owned = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(Set(owned.json.keys), ["id", "state", "actions", "status"])
        XCTAssertEqual(owned["state"] as? String, "working")
        XCTAssertNil(owned["host"])
        XCTAssertNil((owned["review"] as? [String: Any])?["reviewToken"])
        XCTAssertEqual(preparationCount, 1)

        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        let restored = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        let restoredToken = try XCTUnwrap((restored["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertNotEqual(restoredToken, initialToken)
        XCTAssertEqual(preparationCount, 2)
    }

    func testCachedControllerShowsWorkingAfterForeignClaim() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 23, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let initial = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )
        XCTAssertNotNil((initial["review"] as? [String: Any])?["reviewToken"])
        try await store.holdForeignClaim(handle: snapshot.handle)

        let response = await controller.dispatchJSON(
            request: request,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["state"] as? String, "working")
        XCTAssertNil(response["host"])
        XCTAssertNil((response["review"] as? [String: Any])?["reviewToken"])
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

    func testTransactionPresentationRetainsEditsAndSessionWithoutChangingIntent() async throws {
        let fixture = try ApprovedExecutionTestFixture()
        try fixture.establishGrant(popupTestAccountDescriptor(), network: popupTransactionNetwork())
        let snapshot = try fixture.enqueue(id: 43, name: "signTransaction", provider: .ethereum, body: [
            "address": popupTestAccount().address,
            "chainId": popupTransactionNetwork().chainIdHexString,
            "object": ["from": popupTestAccount().address,
                       "to": popupReadyTransaction().to,
                       "nonce": "0x0", "gas": "0x5208", "gasPrice": "0xa", "value": "0x0"],
        ])
        let session = PopupRequestSession(intent: try reviewIntentForTesting(
            binding: XCTUnwrap(snapshot.requestBinding), action: popupTransactionAction()
        ), transactionApprovalOperations: popupImmediateTransactionOperations())
        let transaction = try XCTUnwrap(session.transaction)
        defer { session.invalidate() }
        transaction.start()
        await settleTransactionPreparation(transaction)
        guard case .approveTransaction(let original) = session.preparedAction else {
            return XCTFail("Expected transaction intent")
        }
        XCTAssertTrue(transaction.applyEdits(.custom(.init(
            nonce: "7", gasPriceGwei: "0.00000002",
            maxPriorityFeePerGasGwei: nil, maxFeePerGasGwei: nil
        )), chain: popupTransactionNetwork()))
        await settleTransactionPreparation(transaction)
        let token = try XCTUnwrap(session.beginApproval())
        XCTAssertTrue(session.acceptClaim(token: token))
        XCTAssertTrue(session.returnToReview(token: token))
        XCTAssertNotEqual(session.reviewToken, token)
        session.rotateReviewToken()

        for _ in 0..<2 {
            guard case .review(let presentation) = session.publicPresentation,
                  case .approveTransaction(let action, let presented) = presentation.content,
                  case .approveTransaction(let canonical) = session.preparedAction else {
                return XCTFail("Expected transaction presentation")
            }
            XCTAssertTrue(session.transaction === transaction)
            XCTAssertEqual(presented.snapshot.transaction.decimalNonceString, "7")
            XCTAssertEqual(presented.snapshot.transaction.preparedFee, .legacy(gasPrice: 20))
            XCTAssertEqual(action.transaction.id, original.transaction.id)
            XCTAssertEqual(action.transaction.nonce, original.transaction.nonce)
            XCTAssertEqual(action.transaction.preparedFee, original.transaction.preparedFee)
            XCTAssertEqual(canonical.transaction.nonce, original.transaction.nonce)
            XCTAssertEqual(canonical.transaction.preparedFee, original.transaction.preparedFee)
        }
    }

    func testReviewPresentationTitlesCoverEveryAction() throws {
        let selection = SelectAccountAction(coinType: .ethereum, selectedAccounts: [], initiallyConnectedProviders: [], network: nil)
        let message = SignMessageAction(subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8))))
        let cases: [(InpageProvider, String?, DappRequestAction, String)] = [
            (.ethereum, "requestAccounts", .selectAccount(selection), Strings.connectWallet),
            (.unknown, nil, .switchAccount(selection), Strings.switchAccount),
            (.ethereum, "signPersonalMessage", .approveMessage(message), message.subject.title),
            (.ethereum, "signTransaction", popupTransactionAction(), Strings.sendTransaction),
            (.ethereum, "addEthereumChain", .addEthereumChain(.init(chainToAdd: popupTestNetwork())), Strings.addNetwork),
        ]
        let presenter = PopupApprovalStatePresenter(environment: popupPresentationEnvironment(), messages: ApplicationServices.shared.messages)
        for (index, item) in cases.enumerated() {
            let raw = try popupSnapshot(id: 430 + index, provider: item.0, method: item.1)
            let binding = try requestBindingForTesting(XCTUnwrap(raw.request))
            let session = PopupRequestSession(intent: try reviewIntentForTesting(binding: binding, action: item.2),
                transactionApprovalOperations: unusedPopupTransactionOperations())
            defer { session.invalidate() }
            guard case .review(let projection) = session.publicPresentation else {
                return XCTFail("Expected projected review")
            }
            XCTAssertEqual(projection.reviewToken, session.reviewToken)
            let state = presenter.state(id: session.handle.id, presentation: session.publicPresentation)
            guard case .review(let review, _, _) = state.content else {
                return XCTFail("Expected review title")
            }
            XCTAssertEqual(review.title, item.3)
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

    func testStaleReviewTokenRejectsApproveAndMutation() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 3, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: 3,
            requestToken: snapshot.handle.requestToken
        )
        let state = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )
        XCTAssertNotNil((state["review"] as? [String: Any])?["reviewToken"] as? String)

        for subject in ["approveRequest", "applyTransactionEdits", "retryTransaction"] {
            let payload: [String: Any]? = subject == "retryTransaction" ? nil : subject == "approveRequest"
                ? [:]
                : ["mode": "suggested"]
            let request = try popupCommand(
                subject: subject,
                id: 3,
                requestToken: snapshot.handle.requestToken,
                reviewToken: UUID().uuidString.lowercased(),
                payload: payload
            )
            let response = await controller.dispatchJSON(
                request: request,
                profileIdentifier: nil
            )
            XCTAssertEqual(response["status"] as? String, "ignored")
        }
        let staleEvents = await store.events()
        XCTAssertTrue(staleEvents.isEmpty)
    }

    func testAddChainApprovalSkipsRevisionsAndRejectUsesSingleActionPath() async throws {
        let store = try makeStore()
        let approved = try await enqueue(popupSnapshot(id: 4, provider: .ethereum, method: "addEthereumChain"), in: store)
        let controller = popupController(store: store)
        let reviewToken = try await materializeToken(
            controller: controller,
            snapshot: approved
        )
        let approve = try popupCommand(
            subject: "approveRequest",
            id: 4,
            requestToken: approved.handle.requestToken,
            reviewToken: reviewToken,
            payload: [:]
        )
        let approvalResponse = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let approvalEvents = await store.events()
        XCTAssertEqual(approvalResponse["status"] as? String, "ok")
        XCTAssertEqual(approvalEvents, ["claim", "complete"])
        let approvalWasCommitted = await store.completedApprovalWasCommitted(
            handle: approved.handle
        )
        XCTAssertTrue(approvalWasCommitted)

        let rejected = try await enqueue(popupSnapshot(id: 5, provider: .ethereum, method: "addEthereumChain"), in: store)
        _ = try await materializeToken(
            controller: controller,
            snapshot: rejected
        )
        let reject = try popupCommand(
            subject: "rejectRequest",
            id: 5,
            requestToken: rejected.handle.requestToken
        )
        _ = await controller.dispatchJSON(
            request: reject,
            profileIdentifier: nil
        )
        let rejectionEvents = await store.events()
        XCTAssertEqual(rejectionEvents.last, "reject")

        XCTAssertThrowsError(try popupCommand(
            subject: "rejectRequest",
            id: 6,
            requestToken: rejected.handle.requestToken,
            reviewToken: UUID().uuidString.lowercased()
        ))
    }

    func testColdControllerRejectsQueuedHandleWithoutMaterializingSession() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 25, provider: .ethereum, method: "addEthereumChain"), in: store)
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                    preparations += 1
                    return .approval(.addEthereumChain(AddEthereumChainAction(
                        chainToAdd: popupTestNetwork()
                    )))
                }
            )
        )
        let reject = try popupCommand(
            subject: "rejectRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )

        let response = await controller.dispatchJSON(
            request: reject,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(preparations, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["reject"])
    }

    func testFailedRejectPreservesCachedReviewSession() async throws {
        for (result, expectedStatus) in [
            (ExtensionBridge.StoreMutationResult.ownershipLost, "ignored"),
            (.retryablePersistenceFailure, "unavailable"),
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 27, provider: .ethereum, method: "addEthereumChain"), in: store)
            var preparations = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { request in
                        preparations += 1
                        return .approval(.addEthereumChain(AddEthereumChainAction(
                            chainToAdd: popupTestNetwork()
                        )))
                    }
                )
            )
            let originalToken = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )
            await store.forceNextRejectResult(result)
            let reject = try popupCommand(
                subject: "rejectRequest",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )

            let response = await controller.dispatchJSON(
                request: reject,
                profileIdentifier: nil
            )
            let retainedToken = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )

            XCTAssertEqual(response["status"] as? String, expectedStatus)
            XCTAssertEqual(retainedToken, originalToken)
            XCTAssertEqual(preparations, 1)
        }
    }

    func testAuthenticationCancellationReleasesClaimAndReturnsToReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 6, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let processor = CompactPopupProcessor { request in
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
            walletEnvironment: popupWalletEnvironment(
                unlockWallets: { _, _ in .canceled }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest",
            id: 6,
            requestToken: snapshot.handle.requestToken,
            reviewToken: token,
            payload: [:]
        )
        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let releaseEvents = await store.events()
        XCTAssertEqual(releaseEvents, ["claim", "abandon"])
        let refreshed = try popupCommand(
            subject: "getApprovalState",
            id: 6,
            requestToken: snapshot.handle.requestToken
        )
        let state = await controller.dispatchJSON(
            request: refreshed,
            profileIdentifier: nil
        )
        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertNotEqual((state["review"] as? [String: Any])?["reviewToken"] as? String, token)
        XCTAssertEqual(state["actions"] as? [String], ["approve", "reject"])
        XCTAssertNil(state["error"])
    }

    func testUnavailableAuthenticationKeepsFeedbackUntilFreshReviewRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 725, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        var authentications = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in
                authentications += 1
                return authentications == 1 ? .unavailable : .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let failed = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(failed["state"] as? String, "error")
        XCTAssertEqual(failed["error"] as? String, Strings.somethingWentWrong)
        XCTAssertEqual(failed["actions"] as? [String], ["retry", "reject"])
        XCTAssertNil(failed["review"])

        let stale = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(stale["error"] as? String, Strings.somethingWentWrong)
        XCTAssertEqual(authentications, 1)

        let retried = await controller.dispatchJSON(request: try popupCommand(
            subject: "retryApproval", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        let freshToken = try XCTUnwrap((retried["review"] as? [String: Any])?["reviewToken"] as? String)
        XCTAssertEqual(retried["state"] as? String, "review")
        XCTAssertNil(retried["error"])
        XCTAssertNotEqual(freshToken, token)
        let oldApproval = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(oldApproval["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)

        let cancelled = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: freshToken, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(cancelled["state"] as? String, "review")
        XCTAssertNotEqual((cancelled["review"] as? [String: Any])?["reviewToken"] as? String, freshToken)
        XCTAssertNil(cancelled["error"])
        XCTAssertEqual(authentications, 2)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "claim", "abandon"])
    }

    func testFailedClaimReleaseDoesNotRestoreActionableReview() async throws {
        for result in [
            ExtensionBridge.StoreMutationResult.retryablePersistenceFailure,
            .ownershipLost,
        ] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 476, provider: .ethereum, method: "signPersonalMessage"), in: store)
            var originalClaim: ExtensionBridge.ApprovalClaim?
            if result == .retryablePersistenceFailure {
                await store.forceNextAbandonResult(result)
            } else {
                await store.observeNextClaim { originalClaim = $0 }
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(
                    unlockWallets: { _, _ in
                        if result == .ownershipLost {
                            do {
                                let claim = try XCTUnwrap(originalClaim)
                                let released = await store.bridge.abandon(claim: claim)
                                XCTAssertEqual(released, .persisted)
                                try await store.holdForeignClaim(handle: snapshot.handle)
                            } catch {
                                XCTFail("Failed to transfer claim ownership: \(error)")
                            }
                        }
                        return .canceled
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
                        XCTFail("A failed release must not sign")
                        return approvedFailureForTesting(.internalError, permit: permit)
                    }) { request in
                        .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage,
                            walletId: "wallet",
                            account: popupTestAccount(),
                            meta: "reviewed",
                            payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    }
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
            XCTAssertEqual(state["state"] as? String, result == .retryablePersistenceFailure ? "error" : "working")
            XCTAssertNil((state["review"] as? [String: Any])?["reviewToken"])
            XCTAssertEqual(state["actions"] as? [String], result == .retryablePersistenceFailure ? ["retry", "reject"] : [])
            if result == .retryablePersistenceFailure {
                XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
            }
            let repeated = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(repeated["status"] as? String, "ignored")
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
        }
    }

    func testSigningApprovalTakesExecutionDeadlineFromNativeClaim() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let store = try makeStore(clock: { now })
        let snapshot = try await enqueue(popupSnapshot(id: 59, provider: .ethereum, method: "signPersonalMessage"), in: store)
        var capturedDeadline: Date?
        await store.observeNextClaim { capturedDeadline = $0.executionDeadline }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in .canceled }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor { _ in
                    .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                },
                clock: { now }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        _ = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(capturedDeadline, now.addingTimeInterval(150))
    }

    func testAuthenticationCancellationDoesNotRestoreUnavailableReviewContext() async throws {
        for unavailable in ["authority", "catalog", "account", "network"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 728, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var currentCatalog: WalletReviewCatalog? = catalog
            var networkAvailable = true
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(reviewCatalog: { currentCatalog }) { _, _ in
                    switch unavailable {
                    case "authority": await store.setAuthorityCurrent(false)
                    case "catalog": currentCatalog = nil
                    case "account":
                        currentCatalog = WalletReviewCatalog(
                            identity: catalog.identity, orderedAccounts: [],
                            knownAccounts: catalog.knownAccounts
                        )
                    case "network": networkAvailable = false
                    default: XCTFail("Unexpected unavailable context")
                    }
                    return .canceled
                },
                loadsTransactionContext: false,
                transactionApprovalOperations: .init(
                    prepare: popupImmediateTransactionOperations().prepare,
                    preflight: { transaction, _ in
                        XCTFail("Canceled authentication must not preflight")
                        return .safe(popupTransactionEstimate())
                    }
                ),
                approvalNetworkResolver: { networkAvailable ? popupApprovalNetwork(chainID: $0) : .unavailable },
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("Unavailable review context must not execute")
                    return .rollback
                }) { _ in .approval(popupTransactionAction()) })
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
            )
            let result = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(result["state"] as? String, "error", unavailable)
            XCTAssertNil(result["review"], unavailable)
            XCTAssertEqual(result["actions"] as? [String], ["retry", "reject"], unavailable)
            let repeated = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            XCTAssertEqual(repeated["status"] as? String, "ignored", unavailable)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"], unavailable)
        }
    }

    func testCallerCancellationDuringAuthenticationReviewRestorationRemainsInterrupted() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 729, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(unlockWallets: { _, _ in
                await store.suspendNextAuthorityCheck()
                return .canceled
            }),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Caller cancellation must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task { await controller.dispatchJSON(request: approve, profileIdentifier: nil) }
        try await waitForEvent("authorityCheckStarted", store: store)
        task.cancel()
        await store.resumeAuthorityCheck()
        let result = await task.value
        XCTAssertEqual(result["state"] as? String, "error")
        XCTAssertEqual(result["error"] as? String, Strings.approvalInterrupted)
        XCTAssertNil(result["review"])
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon", "authorityCheckStarted"])
    }

    func testAuthenticationDeadlineReleasesClaimAndInvalidatesSignerRegardlessOfTimerOrder() async throws {
        for timeoutWins in [false, true] {
            let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
            let store = try makeStore(clock: { clock.date })
            let snapshot = try await enqueue(popupSnapshot(
                id: 603, provider: .ethereum, method: "signPersonalMessage"
            ), in: store)
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            let signingAccess = PopupSigningProbe()
            var signer: WalletSigningPreparation!
            let unlockGate = makeGate()
            let timeoutGate = makeGate()
            let cancelled = timeoutWins ? expectation(description: "deadline cancels authentication") : nil
            let finished = expectation(description: "approval releases at deadline")
            let timerReturned = expectation(description: "authentication timer returned")
            var authenticationStarted = false
            var executionCount = 0
            var observedDeadline: Date?
            await store.observeNextClaim { claim in
                clock.setDate(claim.executionDeadline.addingTimeInterval(-0.01))
            }
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { catalog },
                    unlockWallets: { _, authorization in
                        signer = makeWalletSigningPreparationForTesting(
                            scope: authorization,
                            isCurrent: { true },
                            sign: { operation, _ in await signingAccess.sign(operation) },
                            retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                            commit: .vault(acquire: { WalletExecutionLease(release: {}) }),
                            clock: { clock.date }
                        )
                        authenticationStarted = true
                        return await withTaskCancellationHandler {
                            await unlockGate.wait()
                            return .unlocked(catalog: catalog, preparation: signer)
                        } onCancel: {
                            cancelled?.fulfill()
                        }
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { request, _, _, permit in
                        executionCount += 1
                        return approvedFailureForTesting(.internalError, permit: permit)
                    }) { _, _ in
                        .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    },
                    clock: { clock.date },
                    waitForExecutionDeadline: { deadline in
                        observedDeadline = deadline
                        await timeoutGate.wait()
                        if !timeoutWins { XCTAssertTrue(Task.isCancelled) }
                        clock.setDate(deadline)
                        timerReturned.fulfill()
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let request = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
            )
            let approval = Task { @MainActor in
                _ = await controller.dispatchJSON(request: request, profileIdentifier: nil)
                finished.fulfill()
            }
            try await waitForCondition { authenticationStarted && observedDeadline != nil }
            XCTAssertEqual(try XCTUnwrap(observedDeadline).timeIntervalSince(clock.date), 0.01, accuracy: 0.001)
            if timeoutWins {
                timeoutGate.resolve(())
            } else {
                clock.setDate(try XCTUnwrap(observedDeadline))
                unlockGate.resolve(())
            }
            await fulfillment(of: [finished] + [cancelled].compactMap { $0 }, timeout: 1)
            await approval.value
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let retained = try await store.snapshot(handle: snapshot.handle)
            XCTAssertNotEqual(retained.phase, .approving)
            XCTAssertEqual(executionCount, 0)
            XCTAssertTrue(signingAccess.operations.isEmpty)

            unlockGate.resolve(())
            try await waitForCondition { signingAccess.retirementCount > 0 }
            XCTAssertFalse(signer.validateCurrent())
            XCTAssertEqual(executionCount, 0)
            XCTAssertTrue(signingAccess.operations.isEmpty)
            let afterLateResult = await store.events()
            XCTAssertEqual(afterLateResult, events)
            timeoutGate.resolve(())
            await fulfillment(of: [timerReturned], timeout: 1)
        }
    }

    func testReplayOnlyFromAnotherBridgeCancelsPendingPopupAuthentication() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 738, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let replay = try popupReplay(for: snapshot, remainingSeconds: 0)
        let observer = await store.makeObserverBridge()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let gate = makeGate()
        let cancellation = PopupCancellationRecorder()
        let material = PopupSigningProbe()
        var started = false
        var finished = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, scope in
                let preparation = makeWalletSigningPreparationForTesting(
                    scope: scope,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                )
                started = true
                return await withTaskCancellationHandler {
                    await gate.wait()
                    return .unlocked(catalog: catalog, preparation: preparation)
                } onCancel: {
                    cancellation.cancel()
                }
            },
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An expired approval must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished = true
        }
        defer { task.cancel(); gate.resolve(()) }
        try await waitForCondition { started }
        guard case .unavailable = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
            return XCTFail("Replay must wait for the active claim to be released")
        }
        let stopped = await expectEventually(timeout: 5) { cancellation.isCancelled && finished }
        guard stopped else { return }
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        let expired = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(expired.phase, .responded)

        gate.resolve(())
        try await waitForCondition { material.retirementCount == 1 }
        XCTAssertTrue(material.operations.isEmpty)
        let afterLateUnlock = await store.events()
        XCTAssertEqual(afterLateUnlock, events)
    }

    func testShorterReplayDuringPopupAuthenticationExpiresSuspendedPreflight() async throws {
        try await assertPopupPreflightExpires(shortenDuringAuthentication: true)
    }

    func testReplayOnlyFromAnotherBridgeCancelsPendingPopupPreflight() async throws {
        try await assertPopupPreflightExpires(shortenDuringAuthentication: false)
    }

    private func assertPopupPreflightExpires(shortenDuringAuthentication: Bool) async throws {
        let clock = TestClock()
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(id: 739, provider: .ethereum, method: "signTransaction"), in: store)
        let observer = await store.makeObserverBridge()
        let replay = try popupReplay(for: snapshot, remainingSeconds: shortenDuringAuthentication ? 30 : 0)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let material = PopupSigningProbe()
        let authentication = makeGate()
        let preflight = makeGate()
        let cancellation = PopupCancellationRecorder()
        var authenticating = false
        var preflighting = false
        var finished = false
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, scope in
                authenticating = true
                await authentication.wait()
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: scope,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() },
                    clock: { clock.date }
                ))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: .init(prepare: popupImmediateTransactionOperations().prepare) { _, _ in
                preflighting = true
                defer { preflighting = false }
                await withTaskCancellationHandler {
                    await preflight.wait()
                } onCancel: {
                    cancellation.cancel()
                }
                return .safe(popupTransactionEstimate())
            },
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("An expired preflight must not execute")
                return .rollback
            }) { _ in .approval(popupTransactionAction()) }, clock: { clock.date })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished = true
        }
        defer {
            task.cancel()
            authentication.resolve(())
            preflight.resolve(())
        }
        try await waitForCondition { authenticating }
        if shortenDuringAuthentication {
            guard case .accepted(let handle, true, _, .replay, _) = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
                return XCTFail("A shorter positive replay must keep the original claim active")
            }
            XCTAssertEqual(handle, snapshot.handle)
            let observed = expectation(description: "Popup reads the shorter window while authenticating")
            await store.transformNextLoad { current in
                XCTAssertEqual(current.phase, .approving)
                XCTAssertLessThanOrEqual(current.pendingWallDeadline ?? .distantFuture, snapshot.createdAt.addingTimeInterval(30))
                observed.fulfill()
                return current
            }
            await fulfillment(of: [observed], timeout: 5)
        }
        authentication.resolve(())
        try await waitForCondition { preflighting }
        XCTAssertEqual(material.retirementCount, 0)
        if shortenDuringAuthentication {
            clock.setDate(snapshot.createdAt.addingTimeInterval(30))
        } else {
            guard case .unavailable = await observer.enqueue(ingress: replay, profileIdentifier: nil) else {
                return XCTFail("Replay must wait for the active preflight claim to be released")
            }
        }
        let stopped = await expectEventually(timeout: 5) { cancellation.isCancelled && finished }
        guard stopped else { return }
        XCTAssertTrue(preflighting)
        XCTAssertEqual(material.retirementCount, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        let expired = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(expired.phase, .responded)
        let code = await store.completedErrorCode(handle: snapshot.handle)
        XCTAssertEqual(code, ProviderResponseError.userRejectedCode)
        preflight.resolve(())
        try await waitForCondition { !preflighting }
        XCTAssertTrue(material.operations.isEmpty)
        let afterLatePreflight = await store.events()
        XCTAssertEqual(afterLatePreflight, events)
    }

    func testTaskCancellationDuringAuthenticationDiscardsLateUnlockAndRequiresRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 604, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let gate = makeGate()
        let started = expectation(description: "authentication started")
        let stopped = expectation(description: "authentication task canceled")
        let finished = expectation(description: "approval stopped before late unlock")
        let material = PopupSigningProbe()
        var session: WalletSigningPreparation?
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                let unlocked = makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                )
                session = unlocked
                started.fulfill()
                return await withTaskCancellationHandler {
                    await gate.wait()
                    return .unlocked(catalog: catalog, preparation: unlocked)
                } onCancel: {
                    stopped.fulfill()
                }
            },
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                XCTFail("Canceled authentication must not execute")
                return .rollback
            }))
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task {
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            finished.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        await fulfillment(of: [stopped, finished], timeout: 1)
        await task.value
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        XCTAssertTrue(material.operations.isEmpty)
        gate.resolve(())
        try await waitForCondition { material.retirementCount == 1 }
        XCTAssertFalse(try XCTUnwrap(session).validateCurrent())
        let afterLateUnlock = await store.events()
        XCTAssertEqual(afterLateUnlock, events)
        let state = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(state["state"] as? String, "error")
        XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
    }

    func testAuthenticationPreflightCatalogExecutionAndLeaseShareOneDeadline() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
        let deadline = clock.date.addingTimeInterval(150)
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 726, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let authenticationGate = makeGate()
        let executionGate = makeGate()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var deadlines = [Date]()
        var cancelledTimers = 0
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var executionStarted = false
        var transaction = popupReadyTransaction()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                await authenticationGate.wait()
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
            },
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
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
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, permit in
                    executionStarted = true
                    await executionGate.wait()
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _ in .approval(popupTransactionAction()) },
                clock: { clock.date },
                waitForExecutionDeadline: { value in
                    deadlines.append(value)
                    do { try await TestDeferred<Void>().value() }
                    catch { cancelledTimers += 1 }
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let request = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        )
        let task = Task { await controller.dispatchJSON(request: request, profileIdentifier: nil) }
        try await waitForCondition { deadlines.count == 1 }
        clock.setDate(deadline.addingTimeInterval(-50))
        authenticationGate.resolve(())
        try await waitForCondition { deadlines.count == 2 && preflightCompletion != nil }
        clock.setDate(deadline.addingTimeInterval(-5))
        preflightCompletion?(.safe(popupTransactionEstimate()))
        try await waitForCondition { deadlines.count == 6 && executionStarted }
        XCTAssertEqual(deadlines, Array(repeating: deadline, count: 6))
        executionGate.resolve(())
        _ = await task.value
        try await waitForCondition { cancelledTimers == 7 }
        XCTAssertEqual(deadlines, Array(repeating: deadline, count: 7))
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete"])
    }

    func testPreflightWarningAtDeadlineDoesNotRestoreCorrectionReview() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1_900_000_000))
        let deadline = clock.date.addingTimeInterval(150)
        let store = try makeStore(clock: { clock.date })
        let snapshot = try await enqueue(popupSnapshot(
            id: 727, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let material = PopupSigningProbe()
        var preparations = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(reviewCatalog: { catalog }) { _, authorization in
                .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(
                    scope: authorization,
                    sign: { operation, _ in await material.sign(operation) },
                    retireSigningMaterial: { material.retireSigningMaterial() }
                ))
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
                    var updated = transaction
                    updated.replacePreparedFee(.legacy(gasPrice: 25), provenance: .init(gasPrice: .automatic))
                    source.resolve(.walletManagedUpdated(.init(preparedFee: updated.preparedFee!, provenance: updated.feeProvenance), popupTransactionEstimate()))
                    clock.setDate(deadline)
                    return try await source.value(cancellation: nil)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, _, _ in
                    XCTFail("An expired warning must not execute")
                    return .rollback
                }) { _ in
                    preparations += 1
                    return .approval(popupTransactionAction())
                },
                clock: { clock.date }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let response = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)
        XCTAssertEqual(response["state"] as? String, "error")
        XCTAssertNil(response["review"])
        XCTAssertEqual(response["actions"] as? [String], ["retry", "reject"])
        XCTAssertTrue(material.operations.isEmpty)
        XCTAssertEqual(material.retirementCount, 1)
        let polled = await controller.dispatchJSON(request: try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: nil)
        XCTAssertEqual(polled["state"] as? String, "error")
        XCTAssertNil(polled["review"])
        XCTAssertEqual(preparations, 1)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
    }

    func testSupersededAuthenticationInvalidatesSignerAndPreservesReplacementReview() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 608, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signingAccess = PopupSigningProbe()
        let unlockGate = makeGate()
        let started = expectation(description: "authentication started")
        var signer: WalletSigningPreparation!
        var originalClaim: ExtensionBridge.ApprovalClaim?
        var preparations = 0
        var executions = 0
        await store.observeNextClaim { originalClaim = $0 }
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    signer = makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        isCurrent: { true },
                        sign: { operation, _ in await signingAccess.sign(operation) },
                        retireSigningMaterial: { signingAccess.retireSigningMaterial() },
                        commit: .vault(acquire: { WalletExecutionLease(release: {}) })
                    )
                    started.fulfill()
                    await unlockGate.wait()
                    return .unlocked(catalog: catalog, preparation: signer)
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { request, _, _, permit in
                    executions += 1
                    return approvedFailureForTesting(.internalError, permit: permit)
                }) { _, _ in
                    preparations += 1
                    return .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: popupTestAccount(),
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                }
            )
        )
        let originalToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let approve = try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: originalToken, payload: [:]
        )
        let approval = Task { @MainActor in
            await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        }
        await fulfillment(of: [started], timeout: 1)
        let released = await store.bridge.abandon(claim: try XCTUnwrap(originalClaim))
        XCTAssertEqual(released, .persisted)
        await store.setNativeDeliveryReceipt(.init(
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: popupNativeDeliveryOwner(runtime: UUID())
        ), handle: snapshot.handle)
        let read = try popupCommand(
            subject: "getApprovalState", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let nativeOwned = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(nativeOwned["state"] as? String, "working")
        await store.setNativeDeliveryReceipt(nil, handle: snapshot.handle)
        let replacementToken = try await materializeToken(controller: controller, snapshot: snapshot)
        XCTAssertNotEqual(replacementToken, originalToken)
        XCTAssertEqual(preparations, 2)

        unlockGate.resolve(())
        _ = await approval.value
        XCTAssertFalse(signer.validateCurrent())
        XCTAssertGreaterThan(signingAccess.retirementCount, 0)
        XCTAssertTrue(signingAccess.operations.isEmpty)
        XCTAssertEqual(executions, 0)
        let current = await controller.dispatchJSON(request: read, profileIdentifier: nil)
        XCTAssertEqual(current["state"] as? String, "review")
        XCTAssertEqual(current["actions"] as? [String], ["approve", "reject"])
        XCTAssertEqual((current["review"] as? [String: Any])?["reviewToken"] as? String, replacementToken)
        XCTAssertNil(current["error"])
        XCTAssertEqual(preparations, 2)
    }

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

    func testMissingVaultDuringAuthenticationShowsSecureSetupRequired()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 413, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(account: account)
        var currentCatalog: WalletReviewCatalog? = catalog
        let processor = CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
            XCTFail("An unavailable vault must not sign")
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
                reviewCatalog: { currentCatalog },
                unlockWallets: { _, _ in
                    currentCatalog = nil
                    return .unavailable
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

        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let stopped = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )
        XCTAssertEqual(stopped["error"] as? String, Strings.approvalInterrupted)
        XCTAssertNil(stopped["review"])
        let state = try await retryApproval(controller: controller, snapshot: snapshot)
        let events = await store.events()

        XCTAssertEqual(events, ["claim", "abandon"])
        XCTAssertEqual(state["state"] as? String, "error")
        XCTAssertEqual(
            state["error"] as? String,
            Strings.secureApprovalSetupRequired
        )
        XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
        XCTAssertNil((state["review"] as? [String: Any])?["reviewToken"])
    }

    func testChangedVaultDuringAuthenticationReleasesBeforeRematerializing() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 477, provider: .ethereum, method: "signPersonalMessage"), in: store)
        let account = popupTestAccount()
        let original = WalletReviewCatalog(account: account)
        let replacement = WalletReviewCatalog(account: account)
        var currentCatalog: WalletReviewCatalog = original
        var preparedCatalogs = [WalletCatalogIdentity]()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { currentCatalog },
                unlockWallets: { _, authorization in
                    currentCatalog = replacement
                    return .unlocked(catalog: replacement, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { request, approval, walletAccess, permit in
                    XCTFail("A changed catalog must be reviewed before signing")
                    return approvedFailureForTesting(.internalError, permit: permit)
                }) { request, access in
                    preparedCatalogs.append(access.identity)
                    return .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage,
                        walletId: "wallet",
                        account: account,
                        meta: "reviewed",
                        payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                }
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
        _ = await controller.dispatchJSON(
            request: approve,
            profileIdentifier: nil
        )
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "abandon"])
        XCTAssertEqual(preparedCatalogs, [original.identity])
        _ = try await retryApproval(controller: controller, snapshot: snapshot)
        let nextToken = try await materializeToken(controller: controller, snapshot: snapshot)
        XCTAssertNotEqual(nextToken, token)
        XCTAssertEqual(preparedCatalogs, [original.identity, replacement.identity])
    }

    func testRemovedSelectedAccountDuringAuthenticationPersistsDenial() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 813, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(accounts: [
            SpecificWalletAccount(walletId: "wallet", account: account),
            SpecificWalletAccount(walletId: "other-wallet", account: account)
        ])
        let remainingCatalog = WalletReviewCatalog(
            accounts: Array(catalog.orderedAccounts.dropFirst()), identity: catalog.identity
        )
        var currentCatalog = catalog
        var preparedAccounts = [[SpecificWalletAccount]]()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { currentCatalog },
                unlockWallets: { _, _ in
                    currentCatalog = remainingCatalog
                    return .unavailable
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, _, permit in
                    XCTFail("An unavailable selected account must not sign")
                    return approvedFailureForTesting(.internalError, permit: permit)
                }) { _, access in
                    preparedAccounts.append(access.orderedAccounts)
                    return .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: account,
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let response = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertEqual(preparedAccounts, [catalog.orderedAccounts])
        let error = await store.completedErrorCode(handle: snapshot.handle)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete"])
        XCTAssertEqual(error, ProviderResponseError.internalErrorCode)
        let retried = try await retryApproval(controller: controller, snapshot: snapshot)
        XCTAssertEqual(retried["state"] as? String, "missing")
        XCTAssertEqual(preparedAccounts, [catalog.orderedAccounts])
    }

    func testUnavailableReviewedSigningAccountWithUsableSiblingRequiresFreshReview() async throws {
        for provider in [InpageProvider.ethereum, .solana] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 818, provider: provider,
                method: provider == .ethereum ? "signPersonalMessage" : "signMessage"
            ), in: store)
            let account = provider == .ethereum ? popupTestAccount() : popupSolanaTestAccount()
            let selected = SpecificWalletAccount(walletId: "wallet", account: account)
            let sibling = SpecificWalletAccount(walletId: "sibling-wallet", account: account)
            let catalog = WalletReviewCatalog(accounts: [selected, sibling])
            let unavailable = WalletReviewCatalog(
                identity: catalog.identity, orderedAccounts: [sibling], knownAccounts: catalog.knownAccounts
            )
            var currentCatalog = catalog
            let processor = PreparationRecordingDappRequestProcessor()
            var authentications = 0
            let signingAccess = PopupSigningProbe()
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { currentCatalog },
                    unlockWallets: { _, authorization in
                        authentications += 1
                        return .unlocked(catalog: currentCatalog, preparation: makeWalletSigningPreparationForTesting(
                            scope: authorization,
                            sign: { operation, _ in await signingAccess.sign(operation) },
                            retireSigningMaterial: { signingAccess.retireSigningMaterial() }
                        ))
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            guard case .snapshot(let before) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the reviewed grant") }
            currentCatalog = unavailable
            let stopped = await controller.dispatchJSON(request: try popupCommand(
                subject: "getApprovalState", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            ), profileIdentifier: nil)
            XCTAssertEqual(stopped["state"] as? String, "error")
            XCTAssertEqual(stopped["error"] as? String, Strings.secureApprovalSetupRequired)
            XCTAssertEqual(stopped["actions"] as? [String], ["retry", "reject"])
            XCTAssertNil(stopped["review"])
            let staleApprove = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
            )
            _ = await controller.dispatchJSON(request: staleApprove, profileIdentifier: nil)
            let response = await store.response(handle: snapshot.handle)
            let events = await store.events()
            guard case .snapshot(let after) = await store.bridge.configurationSnapshot(
                configurationKey: snapshot.configurationKey, profileIdentifier: snapshot.handle.profileIdentifier
            ) else { return XCTFail("Expected the retained grant") }
            XCTAssertNil(response)
            XCTAssertTrue(events.isEmpty)
            XCTAssertEqual(processor.preparations, 1)
            XCTAssertEqual(authentications, 0)
            XCTAssertTrue(signingAccess.operations.isEmpty)
            XCTAssertEqual(after.version, before.version)
            XCTAssertEqual(after.ethereumAccount, before.ethereumAccount)
            XCTAssertEqual(after.solanaAccount, before.solanaAccount)

            currentCatalog = catalog
            let reviewed = try await retryApproval(controller: controller, snapshot: snapshot)
            let freshToken = try XCTUnwrap((reviewed["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(freshToken, token)
            let stale = await controller.dispatchJSON(request: staleApprove, profileIdentifier: nil)
            XCTAssertEqual(stale["status"] as? String, "ignored")
            XCTAssertEqual(authentications, 0)
            _ = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: freshToken, payload: [:]
            ), profileIdentifier: nil)
            let completed = await store.response(handle: snapshot.handle)
            let signature = try XCTUnwrap(completed?["result"] as? String)
            let signatureData = provider == .ethereum
                ? WalletCrypto.hexData(signature) : WalletCrypto.base58Decode(string: signature)
            XCTAssertEqual(signatureData?.count, provider == .ethereum ? 65 : 64)
            XCTAssertEqual(processor.preparations, 2)
            XCTAssertEqual(authentications, 1)
            XCTAssertEqual(signingAccess.operations.count, 1)
            XCTAssertEqual(signingAccess.operations.first?.approvedAccount.walletID, selected.walletId)
        }
    }

    func testSigningContinuesWhenSiblingAccountBecomesUnavailableDuringAuthentication() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 814, provider: .ethereum, method: "signPersonalMessage"
        ), in: store)
        let account = popupTestAccount()
        let catalog = WalletReviewCatalog(accounts: [
            SpecificWalletAccount(walletId: "wallet", account: account),
            SpecificWalletAccount(walletId: "other-wallet", account: account)
        ])
        let remainingCatalog = WalletReviewCatalog(
            accounts: Array(catalog.orderedAccounts.prefix(1)), identity: catalog.identity
        )
        let currentCatalog = LockedTestValue(catalog)
        var preparations = 0
        let signingAccess = PopupSigningProbe()
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { currentCatalog.value },
                unlockWallets: { _, authorization in
                    currentCatalog.value = remainingCatalog
                    return .unlocked(catalog: currentCatalog.value, preparation: makeWalletSigningPreparationForTesting(
                        scope: authorization,
                        isCurrent: {
                            currentCatalog.value.identity == catalog.identity &&
                                currentCatalog.value.orderedAccounts.contains(where: {
                                    authorization.approvedAccount.matches(walletID: $0.walletId, account: $0.account)
                                })
                        },
                        sign: { operation, _ in await signingAccess.sign(operation) },
                        retireSigningMaterial: { signingAccess.retireSigningMaterial() }
                    ))
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor(execute: { _, _, signer, permit in
                    guard let signer,
                          case .success(.response) = await signer.sign() else {
                        XCTFail("The available selected account must remain authorized to sign")
                        return .rollback
                    }
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _, _ in
                    preparations += 1
                    return .approval(.approveMessage(SignMessageAction(
                        subject: .signPersonalMessage, walletId: "wallet", account: account,
                        meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                    )))
                }
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        _ = await controller.dispatchJSON(request: try popupCommand(
            subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:]
        ), profileIdentifier: nil)

        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(signingAccess.operations.count, 1)
        XCTAssertEqual(signingAccess.operations.first?.approvedAccount, popupTestAccountDescriptor())
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete"])
    }

    func testCachedReviewsRefreshWhenAvailableAccountsChangeWithinSameGeneration() async throws {
        for (index, isSelection) in [false, true].enumerated() {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 815 + index, provider: .ethereum,
                method: isSelection ? "requestAccounts" : "signPersonalMessage"
            ), in: store)
            let account = popupTestAccount()
            let catalog = WalletReviewCatalog(accounts: [
                SpecificWalletAccount(walletId: "wallet", account: account),
                SpecificWalletAccount(walletId: "other-wallet", account: account)
            ])
            let remainingCatalog = WalletReviewCatalog(
                accounts: Array(catalog.orderedAccounts.prefix(1)), identity: catalog.identity
            )
            var currentCatalog = catalog
            var preparedAccounts = [[SpecificWalletAccount]]()
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { currentCatalog },
                    unlockWallets: { _, _ in
                        XCTFail("A stale review token must never start authentication")
                        return .unavailable
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupAccessProcessor { _, access in
                        preparedAccounts.append(access.orderedAccounts)
                        if isSelection {
                            return .approval(.selectAccount(SelectAccountAction(
                                coinType: .ethereum, selectedAccounts: Set(access.orderedAccounts),
                                initiallyConnectedProviders: [], network: popupTransactionNetwork()
                            )))
                        }
                        return .approval(.approveMessage(SignMessageAction(
                            subject: .signPersonalMessage, walletId: "wallet", account: account,
                            meta: "reviewed", payload: .signature(.ethereumPersonalMessage(Data("reviewed".utf8)))
                        )))
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            currentCatalog = remainingCatalog
            let response = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: isSelection ? [
                    "selectedAccounts": [1],
                    "chainId": popupTransactionNetwork().chainIdHexString
                ] : [:]
            ), profileIdentifier: nil)

            XCTAssertEqual(response["status"] as? String, "ignored")
            let refreshedReview = try XCTUnwrap(response["review"] as? [String: Any])
            let refreshedToken = try XCTUnwrap(refreshedReview["reviewToken"] as? String)
            XCTAssertNotEqual(refreshedToken, token)
            XCTAssertEqual(preparedAccounts, [catalog.orderedAccounts, remainingCatalog.orderedAccounts])
            if isSelection {
                XCTAssertEqual((refreshedReview["accounts"] as? [[String: Any]])?.count, 1)
            }
            let unchangedToken = try await materializeToken(controller: controller, snapshot: snapshot)
            XCTAssertEqual(unchangedToken, refreshedToken)
            currentCatalog = catalog
            let restoredToken = try await materializeToken(controller: controller, snapshot: snapshot)
            XCTAssertNotEqual(restoredToken, refreshedToken)
            XCTAssertEqual(preparedAccounts, [
                catalog.orderedAccounts, remainingCatalog.orderedAccounts, catalog.orderedAccounts
            ])
            let events = await store.events()
            XCTAssertTrue(events.isEmpty)
        }
    }

    func testCachedSigningAndSelectionReviewsDetectVaultTombstone()
        async throws {
        for (index, isSelection) in [false, true].enumerated() {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(id: 416 + index, provider: .ethereum, method: isSelection ? "requestAccounts" : "signPersonalMessage"), in: store)
            let account = popupTestAccount()
            let catalog = WalletReviewCatalog(account: account)
            var currentCatalog: WalletReviewCatalog? = catalog
            let processor = CompactPopupAccessProcessor { request, _ in
                if isSelection {
                    return .approval(.selectAccount(SelectAccountAction(
                        coinType: .ethereum,
                        selectedAccounts: [SpecificWalletAccount(
                            walletId: "wallet",
                            account: account
                        )],
                        initiallyConnectedProviders: [],
                        network: popupTransactionNetwork()
                    )))
                }
                return .approval(.approveMessage(SignMessageAction(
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
                    reviewCatalog: { currentCatalog },
                    unlockWallets: { _, _ in
                        XCTFail("Unexpected wallet unlock")
                        return .unavailable
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
                )
            )
            _ = try await materializeToken(
                controller: controller,
                snapshot: snapshot
            )
            currentCatalog = nil
            let stateRequest = try popupCommand(
                subject: "getApprovalState",
                id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken
            )

            let state = await controller.dispatchJSON(
                request: stateRequest,
                profileIdentifier: nil
            )

            XCTAssertEqual(state["state"] as? String, "error")
            XCTAssertEqual(
                state["error"] as? String,
                Strings.secureApprovalSetupRequired
            )
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
            XCTAssertNil((state["review"] as? [String: Any])?["reviewToken"])
        }
    }

    func testCatalogReviewsReloadAccountNamesWithoutRestarting()
        async throws {
        let account = popupTestAccount()
        let accountKey = "wallet-\(account.coin.rawValue)-\(account.derivationPath)"
        for isSelection in [false, true] {
            let suiteName = "PopupMetadataTests.\(UUID().uuidString)"
            let preferences = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
            defer { preferences.removePersistentDomain(forName: suiteName) }
            let readingNames = expectation(description: "The metadata service is reading account names")
            let releaseNames = DispatchSemaphore(value: 0)
            defer { releaseNames.signal() }
            let metadata = WalletsMetadataService(preferences: Defaults(storage: preferences, migration: .owner {
                readingNames.fulfill()
                guard releaseNames.wait(timeout: .now() + 8) == .success else { return nil }
                return ["walletsAndAccountsNames": [accountKey: "Migrated account"]]
            }))
            let store = try makeStore()
            var catalog = WalletReviewCatalog(account: account)
            let processor = CompactPopupAccessProcessor { _, reviewCatalog in
                if isSelection {
                    return .approval(.selectAccount(SelectAccountAction(
                        coinType: .ethereum,
                        selectedAccounts: Set(reviewCatalog.orderedAccounts.prefix(1)),
                        initiallyConnectedProviders: [],
                        network: popupTransactionNetwork()
                    )))
                }
                return .approval(.approveMessage(SignMessageAction(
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
                    unlockWallets: { _, _ in
                        XCTFail("Unexpected wallet unlock")
                        return .unavailable
                    },
                    refreshAccountNames: {
                        await metadata.refreshIfNeeded().value
                    }
                ),
                loadsTransactionContext: false,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor),
                presentationEnvironment: popupPresentationEnvironment(metadata: metadata)
            )
            let first = try await enqueue(popupSnapshot(id: 418, provider: .ethereum, method: isSelection ? "requestAccounts" : "signPersonalMessage"), in: store)
            let next = try await enqueue(popupSnapshot(id: 419, provider: .ethereum, method: isSelection ? "requestAccounts" : "signPersonalMessage"), in: store)
            @MainActor @discardableResult
            func checkReview(_ snapshot: ExtensionBridge.Snapshot, name: String? = nil) async throws -> String {
                let request = try popupCommand(
                    subject: "getApprovalState",
                    id: snapshot.handle.id,
                    requestToken: snapshot.handle.requestToken,
                    payload: ["accountPage": 0]
                )
                let state = await controller.dispatchJSON(
                    request: request,
                    profileIdentifier: nil
                )
                let review = try XCTUnwrap(state["review"] as? [String: Any])
                let renderedAccount = isSelection ? (review["accounts"] as? [[String: Any]])?.first : review["account"] as? [String: Any]
                if let name { XCTAssertEqual(renderedAccount?["name"] as? String, name) }
                XCTAssertEqual(renderedAccount?["address"] as? String, account.address)
                return try XCTUnwrap(review["reviewToken"] as? String)
            }
            var firstReadFinished = false
            let firstRead = Task {
                let token = try await checkReview(first, name: "Migrated account")
                firstReadFinished = true
                return token
            }
            await fulfillment(of: [readingNames], timeout: 3)
            XCTAssertFalse(firstReadFinished)
            releaseNames.signal()
            let firstToken = try await firstRead.value
            let returnedToken = try await checkReview(first, name: "Migrated account")
            XCTAssertEqual(returnedToken, firstToken)

            try Defaults.writeNames([accountKey: "Renamed account"], to: preferences)
            let nextToken = try await checkReview(next, name: "Renamed account")
            let refreshedFirstToken = try await checkReview(first, name: "Renamed account")
            XCTAssertEqual(refreshedFirstToken, firstToken)
            let refreshedToken = try await checkReview(next, name: "Renamed account")
            XCTAssertEqual(refreshedToken, nextToken)
            try Defaults.writeNames([accountKey: "Latest name"], to: preferences)
            let latestToken = try await checkReview(next, name: "Latest name")
            XCTAssertEqual(latestToken, nextToken)

            try Defaults.writeNames([accountKey: "Renamed before retry"], to: preferences)
            let retry = try popupCommand(subject: "retryApproval", id: next.handle.id, requestToken: next.handle.requestToken)
            _ = await controller.dispatchJSON(request: retry, profileIdentifier: nil)
            let oldToken = try await checkReview(next, name: "Renamed before retry")
            XCTAssertEqual(oldToken, nextToken)

            try Defaults.writeNames([accountKey: "Renamed before approval"], to: preferences)
            catalog = WalletReviewCatalog(accounts: catalog.orderedAccounts + [.init(walletId: "sibling", account: account)])
            let approve = try popupCommand(subject: "approveRequest", id: next.handle.id, requestToken: next.handle.requestToken,
                                           reviewToken: oldToken, payload: [:])
            let response = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            let replacement = try XCTUnwrap(response["review"] as? [String: Any])
            XCTAssertEqual(response["status"] as? String, "ignored")
            XCTAssertNotEqual(replacement["reviewToken"] as? String, oldToken)
            let replacementToken = try await checkReview(next, name: "Renamed before approval")
            XCTAssertEqual(replacementToken, replacement["reviewToken"] as? String)
        }
    }

    func testWalletIndependentApprovalDoesNotRequireVaultCatalog()
        async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 414, provider: .ethereum, method: "addEthereumChain"), in: store)
        let processor = CompactPopupProcessor(walletIndependent: true)
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: {
                    XCTFail("Wallet-independent approval must not read the catalog")
                    return nil
                },
                unlockWallets: { _, _ in
                    XCTFail("Unexpected wallet unlock")
                    return .unavailable
                },
                refreshAccountNames: {
                    XCTFail("Wallet-independent approval must not refresh account names")
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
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

        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertEqual((state["review"] as? [String: Any])?["kind"] as? String, "addChain")
        XCTAssertNotNil((state["review"] as? [String: Any])?["reviewToken"])
        XCTAssertNil(state["secureSetupRequired"])
    }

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

    func testTransactionRematerializesAfterRetryableExecutionStartFailure() async throws {
        try await verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: false)
    }

    func testExpiredPreflightAfterSigningAccessValidationReopensReviewWithoutConsent() async throws {
        try await verifyExpiredPreflightRefresh(expiresDuringAuthorization: false)
    }

    func testExpiredPreflightDuringAuthorizationExplainsTheRefreshedReview() async throws {
        try await verifyExpiredPreflightRefresh(expiresDuringAuthorization: true)
    }

    private func verifyExpiredPreflightRefresh(expiresDuringAuthorization: Bool) async throws {
        let clock = TestClock()
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 36, provider: .ethereum, method: "signTransaction"), in: store)
        if expiresDuringAuthorization { await store.failNextAuthorization(with: .preflightExpired) }
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let signing = PopupSigningProbe()
        let consents = LockedTestValue(0)
        var authentications = 0
        var preflights = 0
        var broadcasts = 0
        var validatedAfterFirstPreflight = false
        let controller = makePopupSessionsForTesting(store: store,
            walletEnvironment: PopupWalletEnvironment(reviewCatalog: { catalog }, approvalCatalog: {
                if preflights == 1 && !validatedAfterFirstPreflight {
                    validatedAfterFirstPreflight = true
                    if !expiresDuringAuthorization { clock.advanceUptime(by: 31_000_000_000) }
                }
                return catalog
            }, unlockWallets: { _, scope in
                authentications += 1
                return .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: scope,
                    sign: { operation, _ in await signing.sign(operation) },
                    retireSigningMaterial: { signing.retireSigningMaterial() }))
            }), loadsTransactionContext: false,
            transactionApprovalOperations: .init(prepare: popupImmediateTransactionOperations().prepare, preflight: { _, _ in
                preflights += 1
                return .safe(popupTransactionEstimate(), observedAt: clock.instant)
            }), approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { _, _, signer, permit in
                await popupPreparedBroadcast(permit: permit, signer: signer)
            }) { _ in .approval(popupTransactionAction()) }, broadcaster: PopupBroadcastSender { _, _ in
                broadcasts += 1
                return .notSubmitted(.ethereum(.rpc(.notSubmitted)))
            }, hooks: .init(checkpoint: { _, _ in }, event: { event in
                if event.kind == .consentAccepted { consents.increment() }
            }), monotonicClock: { clock.instant }))

        func approve(_ token: String) async throws -> WireProtocol.JSONObject {
            let request = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
            return try await controller.dispatchPreparedJSON(request: request, profileIdentifier: nil)
        }
        let firstToken = try await materializeToken(controller: controller, snapshot: snapshot)
        let refreshed = try await approve(firstToken)
        let review = try XCTUnwrap(refreshed["review"] as? [String: Any])
        let secondToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertTrue(validatedAfterFirstPreflight)
        XCTAssertEqual(refreshed["state"] as? String, "review")
        XCTAssertEqual(refreshed["error"] as? String, Strings.preflightExpired)
        XCTAssertTrue((refreshed["actions"] as? [String])?.contains("approve") == true)
        XCTAssertNotEqual(firstToken, secondToken)
        XCTAssertEqual(consents.value, expiresDuringAuthorization ? 1 : 0)
        XCTAssertTrue(signing.operations.isEmpty)
        XCTAssertGreaterThan(signing.retirementCount, 0)
        XCTAssertEqual(broadcasts, 0)
        let unrelated = try await enqueue(popupSnapshot(id: 37, profileIdentifier: UUID(), provider: .ethereum,
            method: "signTransaction"), in: store)
        let other = try await controller.dispatchPreparedJSON(request: try popupCommand(subject: "getApprovalState",
            id: unrelated.handle.id, requestToken: unrelated.handle.requestToken), profileIdentifier: unrelated.handle.profileIdentifier)
        XCTAssertEqual(other["state"] as? String, "review")
        XCTAssertNil(other["error"])
        let stale = try await approve(firstToken)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)
        let completed = try await approve(secondToken)
        XCTAssertEqual(completed["state"] as? String, "missing")
        XCTAssertNil(completed["error"])
        XCTAssertEqual(authentications, 2)
        XCTAssertEqual(preflights, 2)
        XCTAssertEqual(consents.value, expiresDuringAuthorization ? 2 : 1)
        XCTAssertEqual(signing.operations.count, 1)
        XCTAssertEqual(broadcasts, 1)
    }

    func testNonceConflictExplainsTheRetryBeforeOfferingAFreshReview() async throws {
        try await verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: true)
    }

    private func verifyTransactionReviewAfterAuthorizationFailure(nonceConflict: Bool) async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 36, provider: .ethereum, method: "signTransaction"), in: store)
        await store.failNextAuthorization(with: nonceConflict ? .nonceConflict : .retryablePersistenceFailure)
        let transaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        var resolveCount = 0
        var authentications = 0
        let pendingNonce = LockedTestValue("0x1")
        var forcedGasChecks = [Bool]()
        let operations = TransactionApprovalOperations(
            prepare: { transaction, forceGasCheck, _ in
                let source = PopupPreparationSource()
                forcedGasChecks.append(forceGasCheck)
                if transaction.nonce == nil { source.yield(.nonce(pendingNonce.value)) }
                source.yield(.gasLimit("0x5208"))
                source.yield(.resolvedFee(.init(preparedFee: .legacy(gasPrice: 10), provenance: .init(gasPrice: .dapp))))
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
            let transaction = popupExecutedTransaction(approval: approval)
            XCTAssertEqual(transaction?.decimalNonceString, nonceConflict ? "9" : "8")
            XCTAssertEqual(transaction?.nonceIsAutomatic, !nonceConflict)
            resolveCount += 1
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
                    authentications += 1
                    if nonceConflict && authentications == 2 { return .canceled }
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: operations,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        var firstToken = try await materializeToken(controller: controller, snapshot: snapshot)
        if nonceConflict {
            let edit = try popupCommand(subject: "applyTransactionEdits", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: firstToken,
                payload: ["mode": "custom", "nonce": "7", "gasPriceGwei": "0.00000001"])
            let edited = try await controller.dispatchPreparedJSON(request: edit, profileIdentifier: nil)
            XCTAssertEqual(edited["status"] as? String, "ok")
            firstToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
        }
        let firstApproval = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: firstToken,
            payload: [:]
        )

        let firstResponse = await controller.dispatchJSON(
            request: firstApproval,
            profileIdentifier: nil
        )
        XCTAssertEqual(firstResponse["status"] as? String, "ok")
        let firstEvents = await store.events()
        XCTAssertEqual(firstEvents, ["claim", nonceConflict ? "returnToReview" : "abandon"])
        XCTAssertEqual(resolveCount, 0)

        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let stopped = await controller.dispatchJSON(request: stateRequest, profileIdentifier: nil)
        XCTAssertEqual(stopped["state"] as? String, "error")
        XCTAssertNil(stopped["review"])
        if nonceConflict {
            XCTAssertEqual(firstResponse["error"] as? String, Strings.nonceConflict)
            XCTAssertEqual(stopped["error"] as? String, Strings.nonceConflict)
            XCTAssertEqual(stopped["actions"] as? [String], ["retry", "reject"])
        }
        pendingNonce.value = "0x8"
        let state = try await retryApproval(controller: controller, snapshot: snapshot)
        let review = try XCTUnwrap(state["review"] as? [String: Any])
        var secondToken = try XCTUnwrap(review["reviewToken"] as? String)
        XCTAssertEqual((review["editor"] as? [String: Any])?["nonce"] as? String, nonceConflict ? "7" : "8")
        XCTAssertEqual(review["manualNonce"] as? String, nonceConflict ? "7" : nil)
        XCTAssertEqual(forcedGasChecks.last, nonceConflict)
        let stale = await controller.dispatchJSON(request: firstApproval, profileIdentifier: nil)
        XCTAssertEqual(stale["status"] as? String, "ignored")
        XCTAssertEqual(authentications, 1)
        XCTAssertEqual(state["state"] as? String, "review")
        XCTAssertTrue((state["actions"] as? [String])?.contains("approve") == true)
        XCTAssertNotEqual(secondToken, firstToken)

        if nonceConflict {
            let edit = try popupCommand(subject: "applyTransactionEdits", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: secondToken,
                payload: ["mode": "custom", "nonce": "9", "gasPriceGwei": "0.00000001"])
            let edited = try await controller.dispatchPreparedJSON(request: edit, profileIdentifier: nil)
            let editedToken = try XCTUnwrap((edited["review"] as? [String: Any])?["reviewToken"] as? String)
            let approve = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: editedToken, payload: [:])
            let cancelled = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            let retained = try XCTUnwrap(cancelled["review"] as? [String: Any])
            XCTAssertEqual(retained["manualNonce"] as? String, "9")
            secondToken = try XCTUnwrap(retained["reviewToken"] as? String)
            XCTAssertNotEqual(secondToken, editedToken)
            let pending = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(pending.requestBinding?.replacementNonce?.nonce, "0x7")
        }

        let secondApproval = try popupCommand(
            subject: "approveRequest",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken,
            reviewToken: secondToken,
            payload: [:]
        )
        let secondResponse = await controller.dispatchJSON(
            request: secondApproval,
            profileIdentifier: nil
        )

        XCTAssertEqual(secondResponse["status"] as? String, "ok")
        XCTAssertEqual(resolveCount, 1)
        XCTAssertEqual(authentications, nonceConflict ? 3 : 2)
        let secondEvents = await store.events()
        XCTAssertEqual(
            secondEvents,
            firstEvents + (nonceConflict ? ["claim", "abandon"] : []) + ["claim", "resolve", "complete"]
        )
    }

    func testTransactionPresentationChangeWhileClaimingRequiresRetry() async throws {
        for result in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
            try await assertTransactionPresentationChangeReturnsToReview(duringAuthorityCheck: false, releaseResult: result)
        }
    }

    func testTransactionPresentationChangeWhileCheckingAuthorityReturnsToReview() async throws {
        try await assertTransactionPresentationChangeReturnsToReview(duringAuthorityCheck: true)
    }

    private func assertTransactionPresentationChangeReturnsToReview(
        duringAuthorityCheck: Bool,
        releaseResult: ExtensionBridge.StoreMutationResult = .persisted
    ) async throws {
        let store = try makeStore()
        if releaseResult != .persisted { await store.forceNextAbandonResult(releaseResult) }
        let snapshot = try await enqueue(popupSnapshot(id: 35, provider: .ethereum, method: "signTransaction"), in: store)
        if duringAuthorityCheck {
            await store.suspendNextAuthorityCheck()
        } else {
            await store.suspendNextClaim()
        }
        var transaction = popupReadyTransaction()
        let network = popupTransactionNetwork()
        var preparationUpdate: ((TransactionDraft) -> Void)?
        var authenticationCount = 0
        var preflightCount = 0
        var resolveCount = 0
        let operations = TransactionApprovalOperations(
            prepare: { incoming, _, _ in
                let source = PopupPreparationSource()
                transaction = popupPreparedTransaction(incoming)
                preparationUpdate = source.yieldPreparedFields
                source.yieldPreparedFields(transaction)
                source.ready()
                return source.stream
            },
            preflight: { transaction, _ in
                let source = PopupPreflightSource()
                preflightCount += 1
                source.resolve(.safe(popupTransactionEstimate()))
                return try await source.value(cancellation: nil)
            }
        )
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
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
        let stateRequest = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let dispatch = Task { @MainActor in
            await controller.dispatchJSON(
                request: approve,
                profileIdentifier: nil
            )
        }

        try await waitForEvent(duringAuthorityCheck ? "authorityCheckStarted" : "claimStarted", store: store)
        var lateTransaction = transaction
        lateTransaction.interpretation = "Late interpretation"
        preparationUpdate?(lateTransaction)
        var observedUpdate = true
        if duringAuthorityCheck {
            observedUpdate = await expectEventually {
                let state = await controller.dispatchJSON(request: stateRequest, profileIdentifier: nil)
                guard let review = state["review"] as? [String: Any],
                      let currentToken = review["reviewToken"] as? String else { return false }
                return review["dataInterpretation"] as? String == "Late interpretation" && currentToken != token
            }
            await store.resumeAuthorityCheck()
        } else {
            await store.resumeClaim()
        }

        let response = await dispatch.value
        guard observedUpdate else { throw PopupRequestSessionsTestError.timedOut }
        let events = await store.events()
        let state = await controller.dispatchJSON(
            request: stateRequest,
            profileIdentifier: nil
        )

        XCTAssertEqual(response["status"] as? String, "ignored")
        XCTAssertEqual(events, duringAuthorityCheck ? ["authorityCheckStarted"] : ["claimStarted", "claim", "abandon"])
        XCTAssertEqual(state["state"] as? String, duringAuthorityCheck ? "review" : "error")
        if releaseResult == .retryablePersistenceFailure {
            XCTAssertEqual(state["error"] as? String, Strings.failedToLoad)
        }
        XCTAssertEqual(
            (state["review"] as? [String: Any])?["dataInterpretation"] as? String,
            duringAuthorityCheck ? "Late interpretation" : nil
        )
        if duringAuthorityCheck {
            let updatedToken = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(updatedToken, token)
        } else {
            XCTAssertNil(state["review"])
            XCTAssertEqual(state["actions"] as? [String], ["retry", "reject"])
            let retried = try await retryApproval(controller: controller, snapshot: snapshot)
            let freshToken = try XCTUnwrap((retried["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(freshToken, token)
        }
        let staleApproval = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(staleApproval["status"] as? String, "ignored")
        XCTAssertEqual(authenticationCount, 0)
        XCTAssertEqual(preflightCount, 0)
        XCTAssertEqual(resolveCount, 0)
    }

    func testCompletedRequestPollingSettlesPendingTransactionPreflight() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(id: 64, provider: .ethereum, method: "signTransaction"), in: store)
        var activeClaim: ExtensionBridge.ApprovalClaim?
        await store.observeNextClaim { activeClaim = $0 }
        var transaction = popupReadyTransaction()
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        var access: WalletSigningPreparation!
        let cancellation = PopupCancellationRecorder()
        var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
        var dispatchCompleted = false
        var executionCount = 0
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: PopupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, authorization in
                    access = makeWalletSigningPreparationForTesting(scope: authorization)
                    return .unlocked(catalog: catalog, preparation: access)
                }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: TransactionApprovalOperations(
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
                    return try await source.value(cancellation: cancellation)
                }
            ),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, _, permit in
                    executionCount += 1
                    return approvedFailureForTesting(.userRejected, permit: permit)
                }) { _ in
                    .approval(.approveTransaction(SendTransactionAction(
                        transaction: transaction,
                        resolvedNetwork: ResolvedEthereumNetwork(
                            network: popupTransactionNetwork(),
                            source: .custom
                        ),
                        walletId: "wallet",
                        account: popupTestAccount()
                    )))
                }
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
            let result = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
            dispatchCompleted = true
            return result
        }
        try await waitForCondition { preflightCompletion != nil }
        _ = try XCTUnwrap(snapshot.request)
        let released = await store.bridge.abandon(claim: try XCTUnwrap(activeClaim))
        XCTAssertEqual(released, .persisted)
        _ = await store.completeImmediate(
            handle: snapshot.handle, expectedBinding: snapshot.requestBinding, resolution: .failure(.userRejected)
        )
        let pending = try popupCommand(subject: "getPendingRequests", id: 99)

        _ = await controller.dispatchJSON(request: pending, profileIdentifier: nil)
        try await waitForCondition { dispatchCompleted }
        let response = await dispatch.value

        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertTrue(cancellation.isCancelled)
        XCTAssertFalse(access.validateCurrent())
        preflightCompletion?(.safe(popupTransactionEstimate()))
        XCTAssertEqual(executionCount, 0)
        let events = await store.events()
        XCTAssertEqual(events, ["claim", "complete", "abandon"])
    }

    func testTransactionPreflightDeadlineReleasesClaimAndIgnoresLateResults() async throws {
        for remainingAfterAuthentication in [0.05, 0] {
            let deadline = Date(timeIntervalSince1970: 1_900_000_000)
            let nativeClock = TestClock(date: deadline.addingTimeInterval(-150))
            let store = try makeStore(clock: { nativeClock.date })
            let snapshot = try await enqueue(popupSnapshot(id: 65, provider: .ethereum, method: "signTransaction"), in: store)
            var transaction = popupReadyTransaction()
            let catalog = WalletReviewCatalog(account: popupTestAccount())
            var access: WalletSigningPreparation!
            let cancellation = PopupCancellationRecorder()
            let deadlineGate = makeGate()
            var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
            var dispatchCompleted = false
            var executionCount = 0
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: PopupWalletEnvironment(
                    reviewCatalog: { catalog },
                    unlockWallets: { _, authorization in
                        access = makeWalletSigningPreparationForTesting(scope: authorization)
                        nativeClock.setDate(deadline.addingTimeInterval(-remainingAfterAuthentication))
                        return .unlocked(catalog: catalog, preparation: access)
                    }
                ),
                loadsTransactionContext: false,
                transactionApprovalOperations: TransactionApprovalOperations(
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
                        return try await source.value(cancellation: cancellation)
                    }
                ),
                approvalNetworkResolver: popupApprovalNetwork,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor(execute: { request, _, _, permit in
                        executionCount += 1
                        return approvedFailureForTesting(.userRejected, permit: permit)
                    }) { _ in
                        .approval(.approveTransaction(SendTransactionAction(
                            transaction: transaction,
                            resolvedNetwork: ResolvedEthereumNetwork(
                                network: popupTransactionNetwork(), source: .custom
                            ),
                            walletId: "wallet", account: popupTestAccount()
                        )))
                    },
                    clock: { nativeClock.date },
                    waitForExecutionDeadline: { deadline in
                        await deadlineGate.wait()
                        guard !Task.isCancelled else { return }
                        nativeClock.setDate(deadline)
                    }
                )
            )
            let token = try await materializeToken(controller: controller, snapshot: snapshot)
            let approve = try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token,
                payload: [:]
            )
            let dispatch = Task { @MainActor in
                let response = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
                dispatchCompleted = true
                return response
            }
            defer {
                deadlineGate.resolve(())
                preflightCompletion?(.unavailable(popupTransactionEstimate()))
            }

            if remainingAfterAuthentication > 0 {
                try await waitForCondition { preflightCompletion != nil }
                XCTAssertFalse(dispatchCompleted)
                deadlineGate.resolve(())
            }
            try await waitForCondition { dispatchCompleted }
            let response = await dispatch.value

            XCTAssertEqual(response["state"] as? String, "error")
            XCTAssertNil(response["review"])
            XCTAssertFalse(access.validateCurrent())
            XCTAssertEqual(preflightCompletion != nil, remainingAfterAuthentication > 0)
            if preflightCompletion != nil { XCTAssertTrue(cancellation.isCancelled) }
            preflightCompletion?(.safe(popupTransactionEstimate()))
            XCTAssertEqual(executionCount, 0)
            let events = await store.events()
            XCTAssertEqual(events, ["claim", "abandon"])
            let stored = try await store.snapshot(handle: snapshot.handle)
            XCTAssertEqual(stored.phase, .queued)
        }
    }

    func testTransactionNoticeReleasesClaimAndRetryRequiresCurrentReview() async throws {
        for releaseResult in [ExtensionBridge.StoreMutationResult.persisted, .ownershipLost, .retryablePersistenceFailure] {
            let store = try makeStore()
            if releaseResult != .persisted { await store.forceNextAbandonResult(releaseResult) }
            let snapshot = try await enqueue(popupSnapshot(id: 34, provider: .ethereum, method: "signTransaction"), in: store)
            var transaction = popupReadyTransaction()
            let network = popupTransactionNetwork()
            var preflightCompletion: ((TransactionFeePreflightResult) -> Void)?
            var preparationCount = 0
            var preflightCount = 0
            var unlockCount = 0
            let incomplete = GasEstimate(info: nil, nextBaseFee: nil, support: .legacy, endpointChainID: 10)
            let operations = TransactionApprovalOperations(
                prepare: { incoming, _, _ in
                    preparationCount += 1
                    let source = PopupPreparationSource()
                    transaction = popupPreparedTransaction(incoming)
                    source.yieldPreparedFields(transaction)
                    if preparationCount == 2 { source.estimate(incomplete) }
                    if preparationCount == 3 { source.estimate(popupTransactionEstimate()) }
                    source.ready()
                    return source.stream
                },
                preflight: { _, _ in
                    let source = PopupPreflightSource()
                    preflightCount += 1
                    preflightCompletion = source.resolve
                    return try await source.value(cancellation: nil)
                }
            )
            let processor = CompactPopupProcessor { request in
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
            let owned = PopupSigningProbe(sign: { _ in .failure(.failedToSign) })
            var access: WalletSigningPreparation!
            let controller = makePopupSessionsForTesting(
                store: store,
                walletEnvironment: popupWalletEnvironment(
                    reviewCatalog: { authenticationCatalog },
                    unlockWallets: { _, authorization in
                        unlockCount += 1
                        access = makeWalletSigningPreparationForTesting(
                            scope: authorization,
                            isCurrent: { true },
                            sign: { operation, _ in await owned.sign(operation) },
                            retireSigningMaterial: { owned.retireSigningMaterial() },
                            commit: .vault(acquire: { WalletExecutionLease(release: {}) })
                        )
                        return .unlocked(catalog: authenticationCatalog, preparation: access)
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
                await controller.dispatchJSON(
                    request: approve,
                    profileIdentifier: nil
                )
            }

            try await waitForCondition { preflightCompletion != nil }
            preflightCompletion?(.unavailable(incomplete))
            let response = await dispatch.value
            let events = await store.events()
            XCTAssertEqual(response["status"] as? String, "ok")
            XCTAssertEqual(events, ["claim", "abandon"])
            XCTAssertEqual(owned.retirementCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            if releaseResult != .persisted {
                XCTAssertEqual(response["state"] as? String, "error")
                XCTAssertNil(response["review"])
                XCTAssertEqual(response["error"] as? String, releaseResult == .retryablePersistenceFailure ? Strings.failedToLoad : Strings.approvalInterrupted)
                continue
            }
            XCTAssertEqual(response["state"] as? String, "review")
            XCTAssertNotNil((response["review"] as? [String: Any])?["notice"])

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
            XCTAssertNotNil((state["review"] as? [String: Any])?["notice"])
            XCTAssertTrue((state["actions"] as? [String])?.contains("retryTransaction") == true)
            XCTAssertFalse((state["actions"] as? [String])?.contains("approve") == true)
            let reviewToken = try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
            XCTAssertNotEqual(reviewToken, token)

            let stale = await controller.dispatchJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: token
            ), profileIdentifier: nil)
            XCTAssertEqual(stale["status"] as? String, "ignored")
            XCTAssertEqual(preparationCount, 1)

            let stillUnavailable = try await controller.dispatchPreparedJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: reviewToken
            ), profileIdentifier: nil)
            XCTAssertEqual(preparationCount, 2)
            XCTAssertEqual(stillUnavailable["status"] as? String, "ok")
            let actions = try XCTUnwrap(stillUnavailable["actions"] as? [String])
            XCTAssertTrue(actions.contains("retryTransaction"))
            XCTAssertFalse(actions.contains("approve"))
            XCTAssertTrue(actions.contains("editTransaction"))
            let review = try XCTUnwrap(stillUnavailable["review"] as? [String: Any])
            XCTAssertNotNil(review["notice"])
            let currentToken = try XCTUnwrap(review["reviewToken"] as? String)
            let prematureApproval = await controller.dispatchJSON(request: try popupCommand(
                subject: "approveRequest", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: currentToken, payload: [:]
            ), profileIdentifier: nil)
            XCTAssertEqual(prematureApproval["status"] as? String, "ignored")
            XCTAssertEqual(unlockCount, 1)
            XCTAssertEqual(preflightCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            let retried = try await controller.dispatchPreparedJSON(request: try popupCommand(
                subject: "retryTransaction", id: snapshot.handle.id,
                requestToken: snapshot.handle.requestToken, reviewToken: currentToken
            ), profileIdentifier: nil)
            XCTAssertEqual(retried["status"] as? String, "ok")
            XCTAssertEqual(preparationCount, 3)
            XCTAssertTrue((retried["actions"] as? [String])?.contains("approve") == true)
            XCTAssertNil((retried["review"] as? [String: Any])?["notice"])
            XCTAssertEqual(unlockCount, 1)
            XCTAssertEqual(preflightCount, 1)
            XCTAssertTrue(owned.operations.isEmpty)
            XCTAssertEqual(owned.retirementCount, 1)
            let eventsAfterRetry = await store.events()
            XCTAssertEqual(eventsAfterRetry, ["claim", "abandon"])
        }
    }

    func testHungBroadcastTimesOutToRecoveryAndInvokesSendOnce() async throws {
        for rejected in [false, true] {
            try await verifyLateBroadcastSettlement(rejected: rejected)
        }
    }

    private func verifyLateBroadcastSettlement(rejected: Bool) async throws {
        let store = try makeStore()
        let started = makeGate()
        let finishRPC = makeGate()
        let snapshot = try await enqueue(popupSnapshot(id: 8, provider: .ethereum, method: "signTransaction"), in: store)
        let hash = try popupTransactionHashForTesting()
        let sender = PopupBroadcastSender { signed, _ in
            XCTAssertEqual(EthereumSigner.transactionHash(signedTransaction: signed), hash)
            await store.record("send")
            started.resolve(())
            await finishRPC.wait()
            return rejected ? .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled)))) : .accepted(hash)
        }
        let processor = CompactPopupProcessor(execute: { _, _, signer, permit in
            await popupPreparedBroadcast(permit: permit, signer: signer)
        }) { _ in .approval(popupTransactionAction()) }
        let catalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { catalog },
                unlockWallets: { _, scope in .unlocked(catalog: catalog, preparation: makeWalletSigningPreparationForTesting(scope: scope)) }
            ),
            loadsTransactionContext: false,
            transactionApprovalOperations: popupImmediateTransactionOperations(),
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor, broadcaster: sender,
                waitForBroadcastTimeout: { _ in await started.wait() })
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let command = try popupCommand(subject: "approveRequest", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken, reviewToken: token, payload: [:])
        let recovered = expectation(description: "Recovery completes while the RPC is still pending")
        let approval = Task { @MainActor in
            _ = await controller.dispatchJSON(request: command, profileIdentifier: nil)
            recovered.fulfill()
        }
        await fulfillment(of: [recovered], timeout: 2)
        let response = await store.response(handle: snapshot.handle)
        let original = try XCTUnwrap(response)
        let checkpointCommitted = await store.checkpointApprovalWasCommitted(handle: snapshot.handle)
        XCTAssertTrue(checkpointCommitted)
        XCTAssertEqual(original["approvalCommitted"] as? Bool, true)
        let error = try XCTUnwrap(original["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual((error["data"] as? [String: Any])?["transactionHash"] as? String, hash)
        guard case .uncertain(hash)? = store.nonceOutcome(for: snapshot.handle) else { return XCTFail("Expected an uncertain checkpoint") }

        finishRPC.resolve(())
        await approval.value
        try await waitForCondition {
            switch (store.nonceOutcome(for: snapshot.handle), rejected) {
            case (.accepted(let settled)?, false), (.rejected(let settled, _)?, true): settled == hash
            default: false
            }
        }
        let finalResponse = await store.response(handle: snapshot.handle)
        XCTAssertEqual(finalResponse as NSDictionary?, original as NSDictionary)
        let events = await store.events()
        XCTAssertEqual(events.filter { $0 == "send" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "complete" }.count, 1)

        let next = try await makeExecutionSetup(store: store, id: 9, automaticNonce: "0x0")
        defer { next.claim.releaseUnapproved() }
        XCTAssertTrue(next.claim.adoptForExecution())
        switch (await store.authorize(claim: next.claim, approval: next.approval), rejected) {
        case (.authorized(let permit), true): permit.releaseLease()
        case (.nonceConflict, false): break
        default: XCTFail("Only a definitive rejection should release the nonce for another automatic transfer")
        }
    }

    func testUnavailableAuthorityPreservesReviewForRetry() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 9,
            provider: .ethereum,
            method: "signPersonalMessage", revisions: popupRevisions(ethereum: 3, solana: 4)), in: store)
        var authenticationCount = 0
        var resolveCount = 0
        let processor = CompactPopupProcessor(execute: { request, approval, walletAccess, permit in
            resolveCount += 1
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
        let authenticationCatalog = WalletReviewCatalog(account: popupTestAccount())
        let controller = makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(
                reviewCatalog: { authenticationCatalog },
                unlockWallets: { _, authorization in
                    authenticationCount += 1
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        await store.setAuthorityCurrent(false)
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
        let events = await store.events()
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)

        XCTAssertEqual(response["status"] as? String, "unavailable")
        XCTAssertEqual(events, [])
        XCTAssertNil(errorCode)
        XCTAssertEqual(authenticationCount, 0)
        XCTAssertEqual(resolveCount, 0)

        let pending = try await store.snapshot(handle: snapshot.handle)
        XCTAssertEqual(pending.phase, .queued)
        let preservedToken = try await materializeToken(controller: controller, snapshot: snapshot)
        XCTAssertEqual(preservedToken, token)

        await store.setAuthorityCurrent(true)
        let retried = await controller.dispatchJSON(request: approve, profileIdentifier: nil)
        XCTAssertEqual(retried["status"] as? String, "ok")
        XCTAssertEqual(authenticationCount, 1)
        XCTAssertEqual(resolveCount, 1)
        let retryError = await store.completedErrorCode(handle: snapshot.handle)
        XCTAssertEqual(retryError, 4001)
    }

    func testRevokedAuthorityCannotBeApproved() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 11,
            provider: .ethereum, method: "signPersonalMessage", revisions: popupRevisions(ethereum: 2, solana: 8)), in: store)
        var authenticationCount = 0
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
                    authenticationCount += 1
                    return .unlocked(catalog: authenticationCatalog, preparation: makeWalletSigningPreparationForTesting(scope: authorization))
                }
            ),
            loadsTransactionContext: false,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            )
        )
        let token = try await materializeToken(controller: controller, snapshot: snapshot)
        let request = try XCTUnwrap(snapshot.request)
        guard case .snapshot(let authority) = await store.bridge.configurationSnapshot(
            configurationKey: request.configurationKey, profileIdentifier: nil
        ), case .revoked = await store.bridge.revoke(
            configurationKey: request.configurationKey, provider: .ethereum,
            attempt: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            expected: authority.version, profileIdentifier: nil
        ) else {
            return XCTFail("Expected account connection to be revoked")
        }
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
        let errorCode = await store.completedErrorCode(handle: snapshot.handle)

        XCTAssertEqual(events, [])
        XCTAssertEqual(errorCode, 4100)
        XCTAssertEqual(authenticationCount, 0)
    }

    #if os(macOS)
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

    func testNativeAgentConfirmationUsesProcessStartWhenLaunchDateIsNil() async throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let processIdentifier = Int32(8_108)
        let processStartDate = Date(timeIntervalSince1970: 3_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            launchDate: processStartDate
        )
        let validRuntime = NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: processStartDate,
            isRunning: { true }
        )
        let reusedPIDRuntime = NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: processStartDate.addingTimeInterval(1),
            isRunning: { true }
        )

        let confirmed = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("Confirmation must not validate code")
                return false
            },
            helpers: { [validRuntime] },
            identity: { _ in identity }
        )).isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: UInt64.max
        )
        XCTAssertTrue(confirmed)
        let replaced = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("A replaced process must not reach code verification")
                return true
            },
            helpers: { [reusedPIDRuntime] },
            identity: { _ in identity }
        )).isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: UInt64.max
        )
        XCTAssertFalse(replaced)
    }

    func testNativeAgentQuitDoesNotTargetReusedProcessIdentifier() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertTrue(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_111,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in
                capturedStartDate.addingTimeInterval(1)
            },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentQuitTargetsOnlyTheRevalidatedProcess() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertTrue(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_112,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in capturedStartDate },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertEqual(targetedProcessIdentifier, 8_112)
    }

    func testNativeAgentCannotQuitWithoutCapturedProcessStart() {
        var targetedProcessIdentifier: Int32?

        XCTAssertFalse(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_115,
            capturedStartDate: nil,
            runningProcessStartDate: { _ in Date() },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentFailsClosedWhenProcessStartLookupBecomesUnavailable() {
        let capturedStartDate = Date(timeIntervalSince1970: 1_000)
        var targetedProcessIdentifier: Int32?

        XCTAssertFalse(NativeAgentRuntime.requestExactReceiptOwnerQuit(
            processIdentifier: 8_114,
            capturedStartDate: capturedStartDate,
            runningProcessStartDate: { _ in nil },
            sendQuitEvent: { processIdentifier in
                targetedProcessIdentifier = processIdentifier
                return true
            }
        ))
        XCTAssertTrue(NativeAgentRuntime.runtimeProcessIsRunning(
            processIdentifier: 8_114,
            capturedStartDate: capturedStartDate,
            isTerminated: false,
            runningProcessStartDate: { _ in nil }
        ))
        XCTAssertNil(targetedProcessIdentifier)
    }

    func testNativeAgentTreatsUnidentifiedLiveProcessAsRunning() {
        XCTAssertTrue(NativeAgentRuntime.runtimeProcessIsRunning(
            processIdentifier: 8_113,
            capturedStartDate: nil,
            isTerminated: false,
            runningProcessStartDate: { _ in nil }
        ))
    }

    func testRuntimeIdentityRejectsLaunchDateWithoutProcessStart() throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let launchedAt = Date(timeIntervalSince1970: 4_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: 8_109,
            bundleURL: bundleURL,
            launchDate: launchedAt
        )

        XCTAssertFalse(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in nil }
        ))
    }

    func testRuntimeIdentityPrefersLiveProcessStartOverLaunchDate() throws {
        let bundleURL = try makePopupLauncherBundle()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let launchedAt = Date(timeIntervalSince1970: 5_000)
        let identity = try popupLauncherRuntimeIdentity(
            processIdentifier: 8_110,
            bundleURL: bundleURL,
            launchDate: launchedAt
        )

        XCTAssertFalse(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in
                launchedAt.addingTimeInterval(1)
            }
        ))
        XCTAssertTrue(identity.matches(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            runningProcessStartDate: { _ in launchedAt }
        ))
    }

    func testNativeCoordinatorOwnsFailedAttemptInterruption() async throws {
        for failure in ["authorization", "completion", "checkpointBefore", "checkpointAfter"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 210, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let request = try XCTUnwrap(snapshot.request)
            let action = nativeIntegrationAction()
            var executions = 0
            var sends = 0
            let notSubmitted = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: request)
                .markingApprovalCommitted()
            let sender = PopupBroadcastSender { _, _ in
                        sends += 1
                        return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))

        }
        let processor = CompactPopupProcessor(execute: { request, _, signer, permit in
                executions += 1
                if failure.hasPrefix("checkpoint") {
                    return await popupPreparedBroadcast(permit: permit, signer: signer)
                }
                return approvedFailureForTesting(.userRejected, permit: permit)
            }) { _ in .approval(action) }
            if failure == "authorization" { await store.failNextAuthorization() }
            if failure == "completion" { await store.failNextCompletion() }
            if failure.hasPrefix("checkpoint") {
                await store.failNextCheckpoint(afterWriting: failure == "checkpointAfter")
            }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                        broadcaster: sender),
                refreshWalletCatalog: {
                    WalletReviewCatalog(account: popupTestAccount())
                },
                    makeSigningPreparation: { makeSourceWalletSigningPreparationForTesting($0) },
                networkResolver: popupApprovalNetwork
            )
            var attempts = 0
            let coordinator = try await makeNativeIntegrationCoordinator(store: store, snapshot: snapshot, action: action) {
                authorization in
                attempts += 1
                let loads = await store.loadCount()
                let result = await finalizer.attempt(consent: authorization)
                let laterLoads = await store.loadCount()
                XCTAssertEqual(loads, laterLoads, "The finalizer must claim directly without a preliminary load")
                XCTAssertEqual(result, .interruptionRequired)
                return result
            }
            coordinator.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
            try await waitForCondition { coordinator.isFinished }
            let observer = await store.makeObserverBridge { io in
                    io.replace = { _, _ in
                        XCTFail("The coordinator must persist interruption before finishing")
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
            let response = await observer.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
            )
            guard case .response(let delivery) = response,
                  let terminal = ResponseToExtension(json: delivery.response.json) else {
                return XCTFail("Expected a terminal response for \(failure)")
            }
            if failure == "checkpointAfter" {
                XCTAssertEqual(terminal.json(messages: .testingEnglish) as NSDictionary,
                               notSubmitted.json(messages: .testingEnglish) as NSDictionary)
                guard case .finished? = coordinator.currentPresentation?.presentation else {
                    return XCTFail("A persisted broadcast checkpoint must remain recoverable")
                }
            } else {
                XCTAssertEqual(terminal.json(messages: .testingEnglish) as NSDictionary, request.response(error: .approvalInterrupted).json(messages: .testingEnglish) as NSDictionary)
                guard case .interrupted? = coordinator.currentPresentation?.presentation else {
                    return XCTFail("Expected the interrupted presentation")
                }
            }
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(executions, failure == "authorization" ? 0 : 1)
            XCTAssertEqual(sends, 0)
        }
    }

    func testNativeCoordinatorRequiresFreshReviewAfterDeliveryOwnerIsCleared() async throws {
        let store = try makeStore()
        let snapshot = try await enqueue(popupSnapshot(
            id: 211, provider: .ethereum, method: "signTransaction"
        ), in: store)
        let action = nativeIntegrationAction()
        let processor = CompactPopupProcessor(execute: { request, _, _, permit in
            XCTFail("A cleared receipt cannot authorize execution")
            return approvedFailureForTesting(.internalError, permit: permit)
        }) { _ in .approval(action) }
        let finalizer = makePopupNativeFinalizerForTesting(
            store: store,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: processor
            ),
            refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
            networkResolver: popupApprovalNetwork
        )
        let observer = await store.makeObserverBridge()
        let coordinator = try await makeNativeIntegrationCoordinator(store: store, snapshot: snapshot, action: action) {
            authorization in
            let cleared = await observer.clearNativeDeliveryReceipt(
                handle: authorization.binding.handle, nativeDeliveryNonce: authorization.nativeReceipt!.nativeDeliveryNonce,
                runtimeInstanceIdentifier: authorization.nativeReceipt!.owner.runtimeInstanceIdentifier
            )
            XCTAssertEqual(cleared, .persisted)
            let result = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(result, .interruptionRequired)
            return result
        }
        coordinator.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
        try await waitForCondition { coordinator.isFinished }
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
        let response = await store.response(handle: snapshot.handle)
        XCTAssertNil(response)
        let retained = try await store.snapshot(handle: snapshot.handle)
        guard case .queued(_, .unowned) = retained.state else {
            return XCTFail("A cleared delivery must require fresh review")
        }
    }

    func testReleasedNativeCoordinatorCannotReplayFailedClaimOrCheckpoint() async throws {
        for failure in ["authorization", "checkpointBefore", "checkpointAfter"] {
            let store = try makeStore()
            let snapshot = try await enqueue(popupSnapshot(
                id: 212, provider: .ethereum, method: "signTransaction"
            ), in: store)
            let request = try XCTUnwrap(snapshot.request)
            let action = nativeIntegrationAction()
            let notSubmitted = EthereumDappRequestProcessor.transactionNotSubmittedResponse(to: request)
                .markingApprovalCommitted()
            var retired = false
            let workAfterRelease = expectation(description: "retired coordinator cannot resume work")
            workAfterRelease.isInverted = true
            let finalizerReturned = expectation(description: "retired finalizer returned")
            var executions = 0
            var sends = 0
            let sender = PopupBroadcastSender { _, _ in
                    if retired { workAfterRelease.fulfill() }
                    sends += 1
                    return .rejected(.ethereum(.rpc(.serverError(-32603, Strings.somethingWentWrong))))

        }
        let processor = CompactPopupProcessor(execute: { request, _, signer, permit in
                if retired { workAfterRelease.fulfill() }
                executions += 1
                return await popupPreparedBroadcast(permit: permit, signer: signer)
            }) { _ in .approval(action) }
            let finalizer = makePopupNativeFinalizerForTesting(
                store: store,
                executionEnvironment: popupExecutionEnvironment(requestProcessor: processor,
                        broadcaster: sender),
                refreshWalletCatalog: { WalletReviewCatalog(account: popupTestAccount()) },
                    makeSigningPreparation: { makeSourceWalletSigningPreparationForTesting($0) },
                networkResolver: popupApprovalNetwork
            )
            var coordinator: NativeApprovalCoordinator?
            weak var weakCoordinator: NativeApprovalCoordinator?
            if failure == "authorization" {
                await store.failNextAuthorization()
                await store.setAuthorizationHook { coordinator = nil }
            } else {
                await store.failNextCheckpoint(afterWriting: failure == "checkpointAfter")
            }
            let completed = expectation(description: "attempt completed")
            let gate = makeGate()
            var captured: ReviewConsent?
            var presentations = 0
            coordinator = try await makeNativeIntegrationCoordinator(
                store: store, snapshot: snapshot, action: action,
                onPresentation: {
                    if retired { workAfterRelease.fulfill() }
                    presentations += 1
                }
            ) { authorization in
                captured = authorization
                let result = await finalizer.attempt(consent: authorization)
                XCTAssertEqual(result, .interruptionRequired)
                completed.fulfill()
                await gate.wait()
                finalizerReturned.fulfill()
                return result
            }
            weakCoordinator = coordinator
            coordinator?.start(nativeDeliveryOwner: popupNativeDeliveryOwner())
            await fulfillment(of: [completed], timeout: 2)
            if failure == "authorization" { XCTAssertNil(weakCoordinator) }
            coordinator = nil
            retired = true
            XCTAssertNil(weakCoordinator)
            let presentationCount = presentations
            let observer = await store.makeObserverBridge()
            let response = await observer.prepareResponseDelivery(
                handle: snapshot.handle, configurationKey: snapshot.configurationKey, document: testDocumentIdentity
            )
            guard case .response(let delivery) = response else {
                return XCTFail("Expected orphaned execution recovery")
            }
            let expected = failure == "checkpointAfter" ? notSubmitted : request.response(error: .approvalInterrupted)
            XCTAssertEqual(delivery.response.json as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            let authorization = try XCTUnwrap(captured)
            let repeated = await finalizer.attempt(consent: authorization)
            XCTAssertEqual(repeated, .responseReady)
            gate.resolve(())
            await fulfillment(of: [finalizerReturned], timeout: 2)
            await fulfillment(of: [workAfterRelease], timeout: 0.1)
            XCTAssertEqual(presentations, presentationCount)
            XCTAssertEqual(executions, failure == "authorization" ? 0 : 1)
            XCTAssertEqual(sends, 0)
            await store.setAuthorizationHook {}
        }
    }

    private func nativeIntegrationAction() -> DappRequestAction {
        popupTransactionAction()
    }

    private func makeNativeIntegrationCoordinator(
        store: ApprovalStoreTestFixture,
        snapshot: ExtensionBridge.Snapshot,
        action: DappRequestAction,
        onPresentation: @escaping () -> Void = {},
        attempt: @escaping @MainActor @Sendable (ReviewConsent) async -> NativeApprovalOperation.Result
    ) async throws -> NativeApprovalCoordinator {
        guard case .approveTransaction(let transfer) = action else { throw PopupRequestSessionsTestError.expectedApprovedTransaction }
        let transaction = try await popupTransactionDecision(transfer.transaction)
        let coordinator = NativeApprovalCoordinator(
            handle: snapshot.handle, nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            store: store.bridge,
            environment: nativeApprovalEnvironmentForTesting(
                now: Date.init, authorityID: NativeApprovalTestAuthorization.authorityID, wait: { _ in await Task.yield() },
                prepare: { binding, _ in preparationForTesting(binding: binding, action: action) },
                attemptNativeDecision: attempt
            )
        )
        coordinator.onEvent = { [weak coordinator] (event: NativeApprovalCoordinator.Event) in
            switch event {
            case .authenticationRequired:
                coordinator?.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
            case .presentationChanged:
                onPresentation()
                if case .approval(let review)? = coordinator?.currentPresentation?.presentation {
                    guard let challenge = review.makeTransactionAuthenticationChallenge(transaction: transaction.review) else {
                        return XCTFail("The live transaction review must issue an authentication challenge")
                    }
                    coordinator?.approveTransaction(transaction, review: review,
                        authorization: NativeApprovalTestAuthorization.grant(challenge))
                }
            }
        }
        return coordinator
    }

    func testNativeAgentLaunchConfigurationIsPrivateAndCopyIsolated() {
        let configuration = NativeAgentRuntime.applicationLaunchConfiguration()

        XCTAssertTrue(configuration.activates)
        XCTAssertFalse(configuration.addsToRecentItems)
        XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
        XCTAssertFalse(configuration.createsNewApplicationInstance)
    }

    func testSafariSandboxAllowsAppleEventsOnlyToAmbient() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent(
            "Safari macOS/Safari.entitlements"
        ))
        let entitlements = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                format: nil
            ) as? [String: Any]
        )

        XCTAssertEqual(
            entitlements[
                "com.apple.security.temporary-exception.apple-events"
            ] as? [String],
            ["org.lil.wallet.ambient"]
        )

        let infoData = try Data(contentsOf: root.appendingPathComponent(
            "Safari macOS/Info.plist"
        ))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: infoData,
                format: nil
            ) as? [String: Any]
        )
        XCTAssertFalse(
            (info["NSAppleEventsUsageDescription"] as? String)?.isEmpty ?? true
        )
    }

    #endif

    private func makeGate() -> TestGate<Void> {
        let gate = TestGate<Void>()
        addTeardownBlock { gate.resolve(()) }
        return gate
    }

    private struct ExecutionSetup {
        let snapshot: ExtensionBridge.Snapshot
        let claim: ExtensionBridge.ApprovalClaim
        let consent: ReviewConsent
        let approval: ResolvedDappApproval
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

    private func makeExecutionSigningSession(_ setup: ExecutionSetup, native: Bool) -> WalletSigningPreparation {
        makeWalletSigningPreparationForTesting(
            scope: WalletSigningScope(
                handle: setup.claim.handle, approvedAccount: popupTestAccountDescriptor(),
                signingDeadline: setup.claim.authority.signingDeadline(for: setup.claim.request)
            ),
            commit: native ? .native : .vault(acquire: { WalletExecutionLease(release: {}) })
        )
    }

    private func execute(
        _ executor: DurableApprovalExecutor,
        setup: ExecutionSetup,
        signing: WalletSigningPreparation?
    ) async -> DurableApprovalExecutor.Result {
        let outcome = await executor.execute(claim: setup.claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: setup.consent, signing: signing)
        }, resolve: { _ in .approved(setup.approval) })
        switch outcome {
        case .finished(let result): return result
        case .preparationStopped(let reason, _): switch reason {}
        }
    }

    private func makeExecutionSetup(
        store: ApprovalStoreTestFixture,
        id: Int,
        native: Bool = false,
        signing: Bool = true,
        automaticNonce: String? = nil
    ) async throws -> ExecutionSetup {
        let snapshot = try await enqueue(popupSnapshot(
            id: id, provider: .ethereum,
            method: signing ? "signTransaction" : "addEthereumChain"
        ), in: store)
        let action: DappRequestAction
        let decision: DappApprovalDecision
        if signing {
            action = popupTransactionAction()
            var transaction = popupReadyTransaction()
            if let automaticNonce { transaction.setSuggestedNonce(automaticNonce) }
            decision = .transaction(try await popupTransactionDecision(transaction))
        } else {
            action = .addEthereumChain(.init(chainToAdd: popupTestNetwork()))
            decision = .addEthereumChain
        }
        let claim: ExtensionBridge.ApprovalClaim
        let consent: ReviewConsent
        if native {
            consent = try await store.prepareNativeApproval(
                handle: snapshot.handle, decision: decision, action: action
            )
            guard case .claimed(let value) = await store.claimNativeExecution(consent: consent) else { throw CocoaError(.fileWriteUnknown) }
            claim = value
        } else {
            consent = try reviewConsentForTesting(
                snapshot: snapshot, action: action, decision: decision,
                approvedAt: snapshot.createdAt
            )
            guard case .claimed(let value) = await store.claim(handle: snapshot.handle) else {
                throw CocoaError(.fileWriteUnknown)
            }
            claim = value
        }
        let approval = try consent.resolve(
            context: approvalResolutionContextForTesting(
                action: consent.intent.action,
                decision: consent.decision,
                accounts: reviewCatalogForTesting(action: action).orderedAccounts
            )
        ).get()
        return ExecutionSetup(snapshot: snapshot, claim: claim, consent: consent, approval: approval)
    }

    private func makeStore(
        clock: @escaping @Sendable () -> Date = { Date() }
    ) throws -> ApprovalStoreTestFixture {
        let store = try ApprovalStoreTestFixture(clock: clock)
        addTeardownBlock { try await store.cleanup() }
        return store
    }

    private func popupRequestObject(_ request: SafariRequest) -> [String: Any] {
        let body: [String: Any]
        switch request.body {
        case .ethereum(let value):
            var json: [String: Any] = ["address": value.address]
            if let chain = value.currentChainId { json["chainId"] = String.hex(chain, withPrefix: true) }
            if let parameters = value.parameters { json["object"] = parameters }
            body = json
        case .solana(let value):
            var parameters = [String: Any]()
            parameters["message"] = value.message
            parameters["messages"] = value.messages
            parameters["transaction"] = value.transaction
            parameters["options"] = value.sendOptions
            parameters["messageEncoding"] = value.signMessageEncoding == .utf8 ? "utf8" : "hex"
            if value.displayHex { parameters["display"] = "hex" }
            body = ["publicKey": value.publicKey, "object": ["params": parameters]]
        case .unknown:
            body = [:]
        }
        return [
            "id": request.id, "name": request.name, "provider": request.provider.rawValue,
            "body": body, "host": request.host, "configurationKey": request.configurationKey,
            "enqueueAttempt": request.enqueueAttempt, "workflowVersion": ExtensionBridge.workflowVersion,
        ]
    }

    private func popupReplay(for snapshot: ExtensionBridge.Snapshot, remainingSeconds: Int) throws -> ExtensionBridge.Ingress {
        let request = try XCTUnwrap(snapshot.request)
        var raw = popupRequestObject(request)
        raw["admissionDeadline"] = request.admissionDeadlineMilliseconds
        raw["authority"] = request.authority?.json
        raw["approvalWindow"] = [
            "deadline": Int(snapshot.createdAt.timeIntervalSince1970 * 1_000) + remainingSeconds * 1_000,
            "remaining": remainingSeconds * 1_000,
        ]
        if remainingSeconds == 0 { raw["replayOnly"] = true }
        guard case .accepted(let replay) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: raw, responseOwner: testDocumentResponseOwner,
            receivedAt: .init(clock: { snapshot.createdAt })
        ) else { throw CocoaError(.coderInvalidValue) }
        return replay
    }

    private func enqueue(
        _ template: ExtensionBridge.Snapshot,
        in store: ApprovalStoreTestFixture
    ) async throws -> ExtensionBridge.Snapshot {
        let request = try XCTUnwrap(template.request)
        let admitted = try await store.enqueue(rawObject: popupRequestObject(request),
            profileIdentifier: template.handle.profileIdentifier, approvedAccount: request.authorizedAccount)
        if let receipt = template.nativeDeliveryReceipt {
            await store.setNativeDeliveryReceipt(receipt, handle: admitted.handle)
        }
        if template.phase == .approving { try await store.holdForeignClaim(handle: admitted.handle) }
        return try await store.snapshot(handle: admitted.handle)
    }

    private func popupController(store: ApprovalStoreTestFixture) -> PopupRequestSessions {
        return makePopupSessionsForTesting(
            store: store,
            walletEnvironment: popupWalletEnvironment(),
            loadsTransactionContext: false,
            approvalNetworkResolver: popupApprovalNetwork,
            executionEnvironment: popupExecutionEnvironment(requestProcessor: CompactPopupProcessor()
            )
        )
    }

    private func retryApproval(
        controller: PopupRequestSessions,
        snapshot: ExtensionBridge.Snapshot
    ) async throws -> WireProtocol.JSONObject {
        try await controller.dispatchPreparedJSON(request: try popupCommand(
            subject: "retryApproval", id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        ), profileIdentifier: snapshot.handle.profileIdentifier)
    }

    private func materializeToken(
        controller: PopupRequestSessions,
        snapshot: ExtensionBridge.Snapshot
    ) async throws -> String {
        let request = try popupCommand(
            subject: "getApprovalState",
            id: snapshot.handle.id,
            requestToken: snapshot.handle.requestToken
        )
        let state = try await controller.dispatchPreparedJSON(
            request: request,
            profileIdentifier: snapshot.handle.profileIdentifier
        )
        return try XCTUnwrap((state["review"] as? [String: Any])?["reviewToken"] as? String)
    }

    private func waitForEvent(
        _ event: String,
        store: ApprovalStoreTestFixture
    ) async throws {
        let observed = expectation(description: event)
        await store.onEvent(event) { observed.fulfill() }
        await fulfillment(of: [observed], timeout: 2)
        guard await store.events().contains(event) else { throw PopupRequestSessionsTestError.timedOut }
    }

    private func waitForCondition(_ condition: () -> Bool) async throws {
        guard await expectEventually(condition) else { throw PopupRequestSessionsTestError.timedOut }
    }
}

@MainActor
private final class CompactPopupProcessor: DappRequestProcessing {
    private let handler: ((SafariRequest) -> UnboundDappRequestPreparation)?
    private let walletIndependent: Bool
    private let execution: (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult
    private let processor = requestProcessorForTesting(ethereumNetworkResolver: popupApprovalNetwork)

    convenience init(
        walletIndependent: Bool = false,
        handler: @escaping (SafariRequest) -> UnboundDappRequestPreparation
    ) {
        self.init(
            walletIndependent: walletIndependent,
            execute: { _, _, _, permit in approvedFailureForTesting(.userRejected, permit: permit) },
            handler: handler
        )
    }

    init(
        walletIndependent: Bool = false,
        execute: @escaping (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult = { _, _, _, permit in
            approvedFailureForTesting(.userRejected, permit: permit)
        },
        handler: ((SafariRequest) -> UnboundDappRequestPreparation)? = nil
    ) {
        self.walletIndependent = walletIndependent
        self.handler = handler
        self.execution = execute
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
        guard let handler else { return await processor.prepare(binding, catalog: catalog) }
        guard catalog != nil || walletIndependent else {
            return .needsCatalog { _ in self.preparation(handler(binding.request), binding: binding) }
        }
        return preparation(handler(binding.request), binding: binding)
    }

    private func preparation(_ unbound: UnboundDappRequestPreparation, binding: ExtensionBridge.RequestBinding) -> DappRequestPreparation {
        switch unbound {
        case .needsCatalog: return .needsCatalog { _ in .unavailable }
        case .immediate(let resolution): return .immediate(resolution)
        case .approval(let action): return preparationForTesting(binding: binding, action: action)
        case .unavailable: return .unavailable
        }
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        guard permit.consumeExecution() else { return .rollback }
        return await execution(permit.request, permit.approval, signer, permit)
    }
}

@MainActor
private final class PreparationRecordingDappRequestProcessor: DappRequestProcessing {
    private let processor: DappRequestProcessor
    private(set) var preparations = 0
    var beforePreparation: (() async -> Void)?

    init(_ processor: DappRequestProcessor = requestProcessorForTesting(ethereumNetworkResolver: popupApprovalNetwork)) {
        self.processor = processor
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
        await beforePreparation?()
        if catalog != nil { preparations += 1 }
        let result = await processor.prepare(binding, catalog: catalog)
        if case .needsCatalog(let resolve) = result {
            return .needsCatalog { catalog in
                self.preparations += 1
                return await resolve(catalog)
            }
        }
        return result
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        await processor.execute(permit: permit, signer: signer)
    }
}

@MainActor
private final class CompactPopupAccessProcessor: DappRequestProcessing {
    private let handler: (SafariRequest, WalletReviewCatalog) -> UnboundDappRequestPreparation
    private let execution: (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult

    init(
        execute: @escaping (SafariRequest, ResolvedDappApproval, (any WalletSigning)?, ExtensionBridge.ApprovedExecutionPermit) async -> ApprovedExecutionResult = { _, _, _, permit in
            approvedFailureForTesting(.userRejected, permit: permit)
        },
        handler: @escaping (SafariRequest, WalletReviewCatalog) -> UnboundDappRequestPreparation
    ) {
        self.handler = handler
        self.execution = execute
    }

    func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) -> DappRequestPreparation {
        guard let catalog else { return .needsCatalog { catalog in self.prepare(binding, catalog: catalog) } }
        switch handler(binding.request, catalog) {
        case .needsCatalog: return .needsCatalog { _ in .unavailable }
        case .immediate(let resolution): return .immediate(resolution)
        case .approval(let action):
            return preparationForTesting(binding: binding, action: action, accounts: catalog.orderedAccounts)
        case .unavailable: return .unavailable
        }
    }

    func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
        guard permit.consumeExecution() else { return .rollback }
        return await execution(permit.request, permit.approval, signer, permit)
    }
}

private final class PopupSigningProbe: Sendable {
    private struct State {
        var recordedOperations = [ApprovedWalletSigningOperation]()
        var invalidations = 0
    }
    private let state = Mutex(State())

    var operations: [ApprovedWalletSigningOperation] {
        state.withLock { $0.recordedOperations }
    }

    var retirementCount: Int {
        state.withLock { $0.invalidations }
    }

    private let signing: @MainActor @Sendable (ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure>

    init(sign: @escaping @MainActor @Sendable (ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> = { walletSigningResultForTesting($0) }) {
        signing = sign
    }

    @MainActor
    func sign(_ operation: ApprovedWalletSigningOperation) async -> Result<WalletSigningOutput, WalletSigningFailure> {
        state.withLock { $0.recordedOperations.append(operation) }
        return await signing(operation)
    }

    func retireSigningMaterial() {
        state.withLock { $0.invalidations += 1 }
    }
}

@MainActor
private final class PopupBroadcastSender: SignedTransactionBroadcasting {
    private let ethereum: (String, ResolvedEthereumNetwork) async -> BroadcastResult

    init(
        ethereum: @escaping (String, ResolvedEthereumNetwork) async -> BroadcastResult = { _, _ in
            .rejected(.ethereum(.rpc(.serverError(4001, Strings.canceled, dataJSON: nil))))
        }
    ) {
        self.ethereum = ethereum
    }

    func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
        switch request {
        case .ethereum(let signed, _, let network):
            return await ethereum(signed, network)
        case .solana:
            XCTFail("Expected an Ethereum broadcast")
            return .notSubmitted(.solana(.notSubmitted))
        }
    }
}

@MainActor
private func popupPreparedBroadcast(
    permit: ExtensionBridge.ApprovedExecutionPermit,
    signer: (any WalletSigning)?
) async -> ApprovedExecutionResult {
    guard let signer,
          case .success(.broadcast(let signed)) = await signer.sign(),
          signed.executionID == permit.executionID else {
        if !Task.isCancelled { XCTFail("Expected a live approved transaction broadcast") }
        return .rollback
    }
    return .broadcast(signed)
}

private extension WalletReviewCatalog {
    init(accounts: [SpecificWalletAccount], identity: WalletCatalogIdentity? = nil) {
        self.init(
            identity: identity ?? WalletCatalogIdentity(
                generation: UUID(),
                catalogData: Data("catalog".utf8)
            ),
            orderedAccounts: accounts
        )
    }

    init(account: WalletAccount) {
        self.init(accounts: [SpecificWalletAccount(walletId: "wallet", account: account)])
    }
}

private func popupExecutedTransaction(approval: ResolvedDappApproval) -> TransactionDraft? {
    guard case .signing(_, .ethereumTransaction(let checked, _)) = approval.kind else { return nil }
    return checked.transaction
}


private final class CompactExecutionLeaseState: Sendable {
    private struct State {
        var held: Bool
        var heldAtDurableCommit = false
        var releasedBeforeBroadcast = false
    }
    private let state: Mutex<State>

    init(held: Bool = true) { state = Mutex(State(held: held)) }
    func acquire() { state.withLock { $0.held = true } }
    var wasHeldAtDurableCommit: Bool { state.withLock { $0.heldAtDurableCommit } }
    var wasReleasedBeforeBroadcast: Bool { state.withLock { $0.releasedBeforeBroadcast } }
    var isReleased: Bool { state.withLock { !$0.held } }
    func observeDurableCommit() { state.withLock { $0.heldAtDurableCommit = $0.heldAtDurableCommit || $0.held } }
    func observeBroadcast() { state.withLock { $0.releasedBeforeBroadcast = !$0.held } }
    func release() { state.withLock { $0.held = false } }
}

private extension SafariRequest {
    func response(error: ProviderResponseError) -> ResponseToExtension {
        ResponseToExtension(for: self, payload: .error(error))
    }
}

private func popupTestNetwork() -> EthereumNetworkFromDapp {
    EthereumNetworkFromDapp(
        chainId: "0x1234",
        rpcUrls: ["https://rpc.example"],
        blockExplorerUrls: [],
        nativeCurrency: .init(decimals: 18, name: "Test Ether", symbol: "TETH"),
        chainName: "Test Network"
    )
}

private func popupTestAccountDescriptor() -> WalletAccountDescriptor {
    WalletAccountDescriptor(walletID: "wallet", account: popupTestAccount())
}

private func popupTestAccount() -> WalletAccount {
    WalletAccount(
        address: "0x0000000000000000000000000000000000000042",
        coin: .ethereum,
        derivation: .default,
        derivationPath: "m/44'/60'/0'/0/0",
        publicKey: "",
        extendedPublicKey: ""
    )
}

private func popupReadyTransaction(gas: String = "0x5208") -> TransactionDraft {
    TransactionDraft(
        from: popupTestAccount().address,
        to: "0x0000000000000000000000000000000000000002",
        nonce: "0x0",
        gas: gas,
        value: "0x0",
        data: "0x",
        feeIntent: .legacy(gasPrice: 10),
        preparedFee: .legacy(gasPrice: 10),
        feeSource: .automatic
    )
}

private func popupPreparedTransaction(_ transaction: TransactionDraft) -> TransactionDraft {
    var prepared = transaction
    prepared.nonce = prepared.nonce ?? "0x0"
    prepared.gas = prepared.gas ?? "0x5208"
    if prepared.preparedFee == nil {
        let requestedFee = prepared.feeIntent.preparedFee
        let fee = requestedFee ?? .legacy(gasPrice: 10)
        prepared.replacePreparedFee(
            fee, provenance: .init(source: requestedFee == nil ? .automatic : .dapp, for: fee)
        )
    }
    return prepared
}

private func popupTransactionAction(gas: String = "0x5208") -> DappRequestAction {
    .approveTransaction(.init(
        transaction: popupReadyTransaction(gas: gas),
        resolvedNetwork: .init(network: popupTransactionNetwork(), source: .custom),
        walletId: "wallet", account: popupTestAccount()
    ))
}

private func popupTransactionHashForTesting() throws -> String {
    let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
    let network = ResolvedEthereumNetwork(network: popupTransactionNetwork(), source: .custom)
    let checked = try XCTUnwrap(preflightedTransactionForTesting(popupReadyTransaction(), reviewedNetwork: network,
        approvedAccount: .init(walletID: "wallet", account: popupTestAccount())))
    let signed = try EthereumSigner.signedTransaction(transaction: checked, privateKey: key, network: network).get()
    return try XCTUnwrap(EthereumSigner.transactionHash(signedTransaction: signed))
}

@MainActor
private func popupImmediateTransactionOperations() -> TransactionApprovalOperations {
    TransactionApprovalOperations(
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
}

private func popupSolanaTestAccount() -> WalletAccount {
    WalletAccount(
        address: "11111111111111111111111111111111",
        coin: .solana,
        derivation: .solanaSolana,
        derivationPath: "m/44'/501'/0'/0'",
        publicKey: "",
        extendedPublicKey: ""
    )
}

private func popupTransactionNetwork() -> EthereumNetwork {
    EthereumNetwork(
        chainId: 10,
        name: "Test",
        symbol: "ETH",
        nativeCurrencyDecimals: 18,
        rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
        isTestnet: true,
        mightShowPrice: false,
        explorer: nil
    )
}

private func popupApprovalNetwork(chainID: Int) -> ApprovalNetworkResolution {
    popupSigningNetwork(chainID: chainID).map(ApprovalNetworkResolution.resolved) ?? .missing
}

private func popupSigningNetwork(chainID: Int) -> ResolvedEthereumNetwork? {
    let network = popupTransactionNetwork()
    guard chainID == network.chainId else { return nil }
    return ResolvedEthereumNetwork(network: network, source: .custom)
}

private func popupTransactionEstimate() -> GasEstimate {
    GasEstimate(
        info: nil,
        nextBaseFee: nil,
        currentBaseFee: nil,
        support: .legacy,
        gasPrice: 10,
        endpointChainID: 10
    )
}

private func popupSwitchSnapshot(
    id: Int,
    address: String,
    requestedChainId: String = "0x1"
) throws -> ExtensionBridge.Snapshot {
    let data = try JSONSerialization.data(withJSONObject: [
        "id": id,
        "name": "switchEthereumChain",
        "provider": "ethereum",
        "host": "wallet.example",
        "configurationKey": "https://wallet.example",
        "enqueueAttempt": String(format: "%032x", id),
        "admissionDeadline": popupRequestAdmissionDeadline,
        "workflowVersion": ExtensionBridge.workflowVersion,
        "body": [
            "address": address,
            "chainId": "0x1",
            "object": ["chainId": requestedChainId],
        ],
    ])
    let request = try XCTUnwrap(SafariRequest(data: data))
    let handle = RequestHandle(
        id: id,
        token: .init(value: UUID()),
        profileIdentifier: nil
    )
    return ExtensionBridge.Snapshot(
        handle: handle,
        state: .queued(request: request, approval: .unowned),
        nativeDeliveryNonce: .init(value: UUID()),
        host: request.host,
        configurationKey: request.configurationKey,
        revisions: popupRevisions(),
        createdAt: Date(),
        enqueueAttempt: request.enqueueAttempt,
        sequence: id
    )
}

private func popupSnapshot(
    id: Int,
    profileIdentifier: UUID? = nil,
    createdAt: Date = Date(),
    provider: InpageProvider = .unknown,
    method: String? = nil,
    transactionGas: String = "0x5208",
    revisions: ProviderRevisions = popupRevisions(),
    phase: RequestPhase = .queued,
    nativeDeliveryReceipt: NativeDeliveryReceipt? = nil
) throws -> ExtensionBridge.Snapshot {
    let name: String
    let body: [String: Any]
    switch provider {
    case .ethereum:
        name = method ?? "requestAccounts"
        if name == "signTransaction" {
            body = [
                "address": popupTestAccount().address,
                "chainId": "0xa",
                "object": [
                    "to": "0x0000000000000000000000000000000000000002",
                    "nonce": "0x0", "gas": transactionGas, "value": "0x0", "data": "0x", "gasPrice": "0xa",
                ],
            ]
        } else if name == "addEthereumChain" {
            let network = popupTestNetwork()
            body = [
                "address": popupTestAccount().address, "chainId": "0x1",
                "object": try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(network)) as? [String: Any]),
            ]
        } else if name == "signPersonalMessage" {
            body = [
                "address": popupTestAccount().address, "chainId": "0x1",
                "object": ["data": WalletCrypto.hexString(data: Data("reviewed".utf8))],
            ]
        } else {
            body = ["address": popupTestAccount().address]
        }
    case .solana:
        name = method ?? "connect"
        let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: popupSolanaTestAccount().address))
        let wireMessage = WalletCrypto.base58Encode(data: SolanaMessageFixture.wireMessage(
            accountKeys: [publicKey], bodyAfterBlockhash: Data.encodeLength(0)
        ))
        let parameters: [String: Any]
        switch name {
        case "signMessage":
            parameters = ["message": WalletCrypto.hexString(data: Data("reviewed".utf8)), "messageEncoding": "hex"]
        case "signAllTransactions":
            parameters = ["messages": [wireMessage]]
        case "signTransaction", "signAndSendTransaction":
            parameters = ["message": wireMessage]
        default:
            parameters = [:]
        }
        body = [
            "publicKey": popupSolanaTestAccount().address,
            "object": ["params": parameters],
        ]
    case .unknown:
        name = "switchAccount"
        body = [:]
    case .multiple:
        throw CocoaError(.coderInvalidValue)
    }
    let data = try JSONSerialization.data(withJSONObject: [
        "id": id,
        "name": name,
        "provider": provider.rawValue,
        "host": "wallet.example",
        "configurationKey": "https://wallet.example",
        "enqueueAttempt": String(format: "%032x", id),
        "admissionDeadline": popupRequestAdmissionDeadline,
        "workflowVersion": ExtensionBridge.workflowVersion,
        "body": body,
    ])
    var request = try XCTUnwrap(SafariRequest(data: data))
    if provider == .ethereum, name != "requestAccounts" { request.authorizedAccount = popupTestAccountDescriptor() }
    if provider == .solana, name != "connect" {
        request.authorizedAccount = WalletAccountDescriptor(walletID: "wallet", account: popupSolanaTestAccount())
    }
    let handle = RequestHandle(
        id: id,
        token: .init(value: UUID()),
        profileIdentifier: profileIdentifier
    )
    let nonce = nativeDeliveryReceipt?.nativeDeliveryNonce ?? NativeDeliveryNonce(value: UUID())
    let state: ExtensionBridge.Snapshot.State
    switch phase {
    case .queued:
        state = .queued(request: request, approval:
            nativeDeliveryReceipt.map { .delivered($0) } ?? .unowned)
    case .approving:
        state = .approving(request: request, nativeApproval: nil)
    case .responded:
        state = .responded
    }
    return ExtensionBridge.Snapshot(
        handle: handle,
        state: state,
        nativeDeliveryNonce: nonce,
        host: request.host,
        configurationKey: request.configurationKey,
        revisions: revisions,
        createdAt: createdAt,
        enqueueAttempt: request.enqueueAttempt,
        sequence: id
    )
}

private func popupRevisions(
    ethereum: Int = 0,
    solana: Int = 0
) -> ProviderRevisions {
    guard let revisions = ProviderRevisions(rawValue: [
        "ethereum": ethereum,
        "solana": solana,
    ]) else {
        preconditionFailure("Invalid test revisions")
    }
    return revisions
}

#if os(macOS)
private func makePopupLauncherBundle(build: String = "148") throws -> URL {
    let bundleURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("popup-launcher-\(UUID().uuidString)")
        .appendingPathExtension("app")
    let contentsURL = bundleURL.appendingPathComponent(
        "Contents",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: contentsURL,
        withIntermediateDirectories: true
    )
    let info: [String: Any] = [
        "CFBundleIdentifier": "org.lil.wallet.ambient",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0.99",
        "CFBundleVersion": build,
    ]
    let data = try PropertyListSerialization.data(
        fromPropertyList: info,
        format: .xml,
        options: 0
    )
    try data.write(
        to: contentsURL.appendingPathComponent("Info.plist"),
        options: .atomic
    )
    return bundleURL
}

private func popupLauncherRuntimeIdentity(
    processIdentifier: Int32,
    bundleURL: URL,
    launchDate: Date
) throws -> AmbientRuntimeIdentity {
    AmbientRuntimeIdentity(
        instanceIdentifier: UUID(),
        processIdentifier: processIdentifier,
        bundlePath: bundleURL.standardizedFileURL.path,
        version: try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: bundleURL)
        ),
        workflowVersion: ExtensionBridge.workflowVersion,
        launchedAt: launchDate
    )
}
#endif

private func popupCommand(
    subject: String,
    id: Int,
    requestToken: String? = nil,
    reviewToken: String? = nil,
    payload: [String: Any]? = nil
) throws -> InternalSafariRequest {
    var value: [String: Any] = [
        "subject": subject,
        "id": id,
        "workflowVersion": ExtensionBridge.workflowVersion,
    ]
    value["requestToken"] = requestToken
    value["reviewToken"] = reviewToken
    value["payload"] = payload
    let data = try JSONSerialization.data(withJSONObject: value)
    return try JSONDecoder().decode(InternalSafariRequest.self, from: data)
}

@MainActor
private func popupWalletEnvironment(
    reviewCatalog: (@MainActor @Sendable () async -> WalletReviewCatalog?)? = nil,
    unlockWallets: @escaping @MainActor @Sendable (String, WalletSigningScope) async -> WalletUnlockResult = { _, _ in .canceled }
) -> PopupWalletEnvironment {
    let catalog = WalletReviewCatalog(account: popupTestAccount())
    return PopupWalletEnvironment(
        reviewCatalog: reviewCatalog ?? { catalog },
        unlockWallets: unlockWallets
    )
}

@MainActor
private extension PopupRequestSessions {
    func dispatchPreparedJSON(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async throws -> WireProtocol.JSONObject {
        var state = await dispatchJSON(request: request, profileIdentifier: profileIdentifier)
        let status = state["status"]
        let deadline = ContinuousClock.now + .seconds(2)
        while let review = state["review"] as? [String: Any],
              review["kind"] as? String == "sendTransaction",
              review["canBackOffRefresh"] as? Bool == false {
            guard ContinuousClock.now < deadline else { throw PopupRequestSessionsTestError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
            state = await dispatchJSON(
                request: try popupCommand(subject: "getApprovalState", id: request.id, requestToken: request.requestToken),
                profileIdentifier: profileIdentifier
            )
        }
        var json = state.json
        json["status"] = status
        return try XCTUnwrap(WireProtocol.JSONObject(json))
    }

    func dispatchJSON(
        request: InternalSafariRequest,
        profileIdentifier: UUID?
    ) async -> WireProtocol.JSONObject {
        let json = popupResponseJSON(await dispatch(request: request, profileIdentifier: profileIdentifier))
        if case .popup(.getPendingRequests) = request.command { return WireProtocol.JSONObject(json)! }
        XCTAssertEqual(Set(json.keys), ["status", "approval"])
        let status = json["status"] as? String
        XCTAssertTrue(["ok", "ignored", "unavailable"].contains(status ?? ""))
        if var approval = json["approval"] as? [String: Any] {
            XCTAssertEqual(approval["id"] as? Int, request.id)
            approval["status"] = status
            return WireProtocol.JSONObject(approval)!
        }
        XCTAssertNotEqual(status, "ok")
        XCTAssertTrue(json["approval"] is NSNull)
        return WireProtocol.JSONObject(json)!
    }
}

@MainActor
private func popupExecutionEnvironment(
    requestProcessor: any DappRequestProcessing,
    broadcaster: (any SignedTransactionBroadcasting)? = nil,
    hooks: AuthorityExecutionHooks = .none,
    broadcastTimeoutNanoseconds: UInt64 = DurableApprovalExecutor.defaultBroadcastTimeoutNanoseconds,
    clock: @escaping @MainActor @Sendable () -> Date = Date.init,
    monotonicClock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    waitForExecutionDeadline: (@MainActor @Sendable (Date) async -> Void)? = nil,
    waitForBroadcastTimeout: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
) -> DurableApprovalExecutor.Environment {
    .init(requestProcessor: requestProcessor, broadcaster: broadcaster ?? RejectingBroadcastForTesting(), hooks: hooks,
        broadcastTimeoutNanoseconds: broadcastTimeoutNanoseconds, clock: clock, monotonicClock: monotonicClock,
        waitForExecutionDeadline: waitForExecutionDeadline, waitForBroadcastTimeout: waitForBroadcastTimeout)
}

@MainActor
private func makePopupSessionsForTesting(
    store: any PopupRequestStore,
    walletEnvironment: PopupWalletEnvironment,
    loadsTransactionContext: Bool,
    transactionApprovalOperations: TransactionApprovalOperations? = nil,
    invalidateNetworkCache: @escaping () -> Void = {},
    loadNetworkCatalog: @escaping @MainActor @Sendable () async -> PopupNetworkCatalog? = {
        .init(networks: AuthorityTestNetworks.ordered, customNetworkIDs: Set(AuthorityTestNetworks.custom.map(\.chainId)))
    },
    approvalNetworkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution = { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
    executionEnvironment: DurableApprovalExecutor.Environment,
    presentationEnvironment: PopupApprovalStatePresenter.Environment? = nil,
    customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) -> CustomNetworkInsertionResult = { _ in .unavailable }
) -> PopupRequestSessions {
    let presentation = presentationEnvironment ?? popupPresentationEnvironment()
    let authority = PopupApprovalAuthority(store: store, walletEnvironment: walletEnvironment, loadsTransactionContext: loadsTransactionContext,
        transactionApprovalOperations: transactionApprovalOperations ?? popupImmediateTransactionOperations(),
        invalidateNetworkCache: invalidateNetworkCache, loadNetworkCatalog: loadNetworkCatalog,
        approvalNetworkResolver: approvalNetworkResolver, executionEnvironment: executionEnvironment,
        approvalSubjectTitle: presentation.approvalSubjectTitle,
        customDefinitionResult: customDefinitionResult, messages: ApplicationServices.shared.messages)
    return PopupRequestSessions(authority: authority, presentation: presentation, messages: ApplicationServices.shared.messages)
}

@MainActor
private func makePopupNativeFinalizerForTesting(
    store: any NativeApprovalStore,
    executionEnvironment: DurableApprovalExecutor.Environment,
    refreshWalletCatalog: @escaping @MainActor () async -> WalletReviewCatalog?,
    makeSigningPreparation: NativeApprovalFinalizer.SigningPreparationFactory? = nil,
    networkResolver: @escaping @MainActor (Int) async -> ApprovalNetworkResolution = { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
    customDefinitionResult: @escaping @MainActor @Sendable (EthereumNetworkFromDapp) async -> CustomNetworkInsertionResult = { _ in .unavailable }
) -> NativeApprovalFinalizer {
    NativeApprovalFinalizer(store: store, executionEnvironment: executionEnvironment, refreshWalletCatalog: refreshWalletCatalog,
        makeSigningPreparation: makeSigningPreparation ?? { makeSourceWalletSigningPreparationForTesting($0) },
        networkResolver: networkResolver, customDefinitionResult: customDefinitionResult)
}

@MainActor
private func popupPresentationEnvironment(metadata: WalletsMetadataService? = nil) -> PopupApprovalStatePresenter.Environment {
    let services = ApplicationServices.shared
    let metadata = metadata ?? services.metadata
    return PopupPresentation.make(prices: services.prices,
        accountName: { metadata.getAccountName(walletId: $0, account: $1) })
}

@_silgen_name("flock")
private func popupTestFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

private func popupOperationLockIsAvailable(at url: URL) throws -> Bool {
    let descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Darwin.close(descriptor) }
    while popupTestFlock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        let failure = errno
        if failure == EINTR { continue }
        if failure == EACCES || failure == EAGAIN || failure == EWOULDBLOCK { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
    }
    _ = popupTestFlock(descriptor, LOCK_UN)
    return true
}

import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import Synchronization
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupAdmissionTests: XCTestCase, PopupTestSupport {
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

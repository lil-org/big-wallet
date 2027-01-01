import WalletDomain
import WalletNetworking
@testable import WalletAuthority
@testable import WalletFlows
import Foundation
import XCTest
@testable import Big_Wallet

@MainActor
final class PopupCatalogTests: XCTestCase, PopupTestSupport {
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
}

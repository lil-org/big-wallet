import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestPermissionTests: StoredRequestTestCase {
    func testAuthorityBootstrapPersistsLedgerAndProfileIdentityAndWarmReadsAreReadOnly() async throws {
        let writes = LockedTestValue(0)
        let synchronizations = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.replace = { data, url in writes.withValue { $0 += 1 }; try baseIO.replace(data, url) }
                io.synchronizePublishedFile = { _ in synchronizations.withValue { $0 += 1 } } }
        ))
        guard case .snapshot(let first) = store.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil) else {
            return XCTFail("Expected initial authority snapshot")
        }
        var observedRoot = try XCTUnwrap(rootURL)
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try observedRoot.setResourceValues(values)
        guard case .snapshot(let second) = store.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil),
              case .snapshot(let other) = store.configurationSnapshot(configurationKey: "https://other.example", profileIdentifier: nil) else {
            return XCTFail("Expected observational authority snapshots")
        }
        XCTAssertEqual(try observedRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        XCTAssertEqual(writes.value, 6)
        XCTAssertEqual(synchronizations.value, 0)
        XCTAssertEqual(first.version, second.version)
        XCTAssertNotEqual(first.version.context, other.version.context)
        XCTAssertEqual((try storedProfile()["origins"] as? [String: Any])?.count, 0)
        XCTAssertNil(first.ethereumAccount)
        XCTAssertNil(first.solanaAccount)
        let original = try Data(contentsOf: defaultProfileURL)
        for index in 0..<(2 * ExtensionRequestProfile.maximumOrigins) {
            guard case .snapshot = store.configurationSnapshot(
                configurationKey: "https://passive-\(index).example", profileIdentifier: nil
            ) else { return XCTFail("Passive configurations must not consume origin capacity") }
        }
        XCTAssertEqual(writes.value, 6)
        XCTAssertEqual(synchronizations.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        XCTAssertEqual((try storedProfile()["origins"] as? [String: Any])?.count, 0)
        for (index, provider) in [InpageProvider.ethereum, .solana].enumerated() {
            let fixture = try makeConnectionFixture(id: 69_000 + index, provider: provider, host: "new-\(index).example")
            let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertTrue(admission.approvalRequired)
        }
    }

    func testIdleConnectionsSurviveUnrelatedHistoryExpiryAcrossStores() async throws {
        useSimulatedUptime()
        for (providerIndex, provider) in [InpageProvider.ethereum, .solana].enumerated() {
            for separateMaintenance in [false, true] {
                let id = 69_100 + providerIndex * 10 + (separateMaintenance ? 5 : 0)
                let old = try makeFixture(id: id, host: "old-\(id).example")
                let oldHandle = try accepted(await bridge.enqueue(ingress: old.ingress, profileIdentifier: nil)).handle
                let completed = await bridge.completeImmediate(handle: oldHandle, resolution: immediateResolution(for: old.request))
                XCTAssertEqual(completed, .persisted)
                guard case .revoked(let revoked) = await bridge.revoke(
                    configurationKey: old.request.configurationKey, provider: .ethereum,
                    attempt: attempt(for: id + 1), expected: old.ingress.authority, profileIdentifier: nil
                ) else { return XCTFail("Expected unrelated revocation history") }
                let initial = try makeConnectionFixture(id: id + 2, provider: provider, host: "idle-\(id).example")
                let watermark = try XCTUnwrap(try storedProfile()["reclaimedAuthorityRevision"] as? Int)
                clock.advance(to: clock.date.addingTimeInterval(3_601))
                let otherProcess = makeBridge(clock: { [clock = clock!] in clock.date })
                if separateMaintenance { await otherProcess.performMaintenance(profileIdentifier: nil) }
                var raw = initial.ingress.canonicalPayload.json
                raw["id"] = id + 3
                raw["enqueueAttempt"] = attempt(for: id + 3)
                raw["admissionDeadline"] = Int(clock.date.addingTimeInterval(ExtensionBridge.requestTTL).timeIntervalSince1970 * 1_000)
                let fresh = try authorityFixture(raw)
                let admitted = try accepted(await otherProcess.enqueue(ingress: fresh.ingress, profileIdentifier: nil))
                XCTAssertTrue(admitted.approvalRequired)
                XCTAssertEqual(admitted.revisions, initial.ingress.authority.revisions)
                guard case .found(let snapshot) = await bridge.load(handle: admitted.handle) else {
                    return XCTFail("An idle page's new connection must remain available for approval")
                }
                XCTAssertEqual(snapshot.request?.authority?.context, initial.ingress.authority.context)
                XCTAssertEqual(snapshot.request?.authority?.revisions, initial.ingress.authority.revisions)
                let current = await otherProcess.authorityIsCurrent(handle: admitted.handle)
                XCTAssertTrue(current)
                let profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
                XCTAssertEqual(profile.reclaimedAuthorityRevision, watermark)
                XCTAssertTrue(profile.mutationReceipts.isEmpty)
                XCTAssertEqual(profile.records.count, 1)
                let storedVersion = ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: old.request.configurationKey).version
                XCTAssertEqual(storedVersion.context, revoked.version.context)
                XCTAssertEqual(storedVersion.revisions, revoked.version.revisions)
                XCTAssertNotNil(profile.origins[old.request.configurationKey])
                let rejected = await otherProcess.reject(handle: admitted.handle)
                XCTAssertEqual(rejected, .persisted)
            }
        }
    }

    @MainActor
    func testMissingOrMismatchedGrantInvalidatesSigningButPreservesCommittedResults() async throws {
        let accounts = [authorityTestAccount(), WalletAccountDescriptor(
            walletID: "solana-wallet", coin: .solana, normalizedAddress: String(repeating: "1", count: 32),
            derivationPath: "m/44'/501'/0'/0'")]
        for (providerIndex, account) in accounts.enumerated() {
            let baseID = 68_000 + providerIndex * 20
            let grant = try await grantAuthority(account, id: baseID)
            let originalData = try Data(contentsOf: defaultProfileURL)
            let grantResponse = try await deliveredAuthority(grant.handle)
            for (index, replaceAccount) in [false, true].enumerated() {
                try originalData.write(to: defaultProfileURL, options: .atomic)
                let pending = try await admittedSigning(account, id: baseID + index * 5 + 1)
                let claimed = try await admittedSigning(account, id: baseID + index * 5 + 2)
                let claim = try approvalClaim(await bridge.claim(handle: claimed.handle))
                let permit = try await reviewedExecution(claim)
                let broadcast = try await admittedBroadcast(account, id: baseID + index * 5 + 3)
                let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
                let broadcastPermit = try await reviewedExecution(broadcastClaim)
                let recovery = broadcastPermit.recoveryResponse
                let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
                XCTAssertEqual(checkpoint, .persisted)
                let before = try await removalSnapshot()
                try mutateStoredPermissions { origins in
                    var origin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
                    let key = account.coin == .ethereum ? "ethereumAccount" : "solanaAccount"
                    if replaceAccount {
                        var replacement = try XCTUnwrap(origin[key] as? [String: Any])
                        replacement["walletID"] = "different-wallet"
                        origin[key] = replacement
                    } else {
                        origin.removeValue(forKey: key)
                    }
                    origins["https://wallet.example"] = origin
                }
                let current = await bridge.authorityIsCurrent(handle: claimed.handle)
                XCTAssertFalse(current)
                let disconnected = try await removalSnapshot()
                XCTAssertNil(disconnected.ethereumAccount)
                XCTAssertNil(disconnected.solanaAccount)
                XCTAssertGreaterThan(disconnected.version.revisions.ethereum, before.version.revisions.ethereum)
                XCTAssertGreaterThan(disconnected.version.revisions.solana, before.version.revisions.solana)
                guard case .responded = await bridge.claim(handle: pending.handle) else {
                    return XCTFail("Missing grants must retire pending signing")
                }
                _ = await completeReviewedExecution(permit, in: bridge)
                for handle in [pending.handle, claimed.handle] {
                    let delivery = try await deliveredAuthority(handle)
                    XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
                }
                broadcastPermit.releaseLease()
                let broadcastDelivery = try await deliveredAuthority(broadcast.handle)
                XCTAssertTrue(NSDictionary(dictionary: recovery.json(messages: .testingEnglish)).isEqual(to: broadcastDelivery.response))
                let retainedGrant = try await deliveredAuthority(grant.handle)
                XCTAssertTrue(NSDictionary(dictionary: grantResponse.response).isEqual(to: retainedGrant.response))
            }
        }
    }

    func testWalletRemovalRepairsPermissionsInInactiveProfiles() async throws {
        let inactiveProfile = UUID()
        _ = try await grantAuthority(authorityTestAccount(), id: 68_100, profileIdentifier: inactiveProfile)
        let url = profileURL(inactiveProfile)
        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        origins["https://wallet.example"] = "unreadable permissions"
        profile["origins"] = origins
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: url, options: .atomic)

        let removed = LockedTestValue(false)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "unrelated-wallet")) { removed.value = true }
        XCTAssertTrue(removed.value)
        let recovered = try await removalSnapshot(profileIdentifier: inactiveProfile)
        XCTAssertNil(recovered.ethereumAccount)
        XCTAssertNil(recovered.solanaAccount)
    }

    @MainActor
    func testManualSwitchInvalidatesOnlySigningRequestsForChangedProviders() async throws {
        let ethereum = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: "solana-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let otherWallet = WalletAccountDescriptor(walletID: "other-wallet", account: solana.account)
        let otherPath = WalletAccountDescriptor(walletID: ethereum.walletID, coin: .ethereum,
            normalizedAddress: ethereum.normalizedAddress, derivationPath: "m/44'/60'/0'/0/1")
        _ = try await grantAuthority(ethereum, id: 68_120)
        _ = try await grantAuthority(solana, id: 68_121)

        let selections: [(ethereum: WalletAccountDescriptor, solana: WalletAccountDescriptor, chainID: String, changed: WalletCoin?)] = [
            (ethereum, solana, "0x1", nil),
            (ethereum, solana, "0xa", .ethereum),
            (ethereum, otherWallet, "0xa", .solana),
            (otherPath, otherWallet, "0xa", .ethereum),
        ]
        for (index, selection) in selections.enumerated() {
            let id = 68_122 + index * 3
            let before = try await removalSnapshot()
            let manual = try makeManualFixture(id: id, enqueueAttempt: attempt(for: id))
            let handle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
            let pendingEthereum = try await admittedSigning(XCTUnwrap(before.ethereumAccount), id: id + 1)
            let pendingSolana = try await admittedSigning(XCTUnwrap(before.solanaAccount), id: id + 2)
            let completion = try await completeApprovedSelection(
                handle: handle, accounts: [selection.ethereum, selection.solana], chainID: selection.chainID
            )
            XCTAssertEqual(completion, .persisted)
            let after = try await removalSnapshot()
            XCTAssertEqual(after.ethereumAccount, selection.ethereum)
            XCTAssertEqual(after.solanaAccount, selection.solana)
            XCTAssertEqual(after.ethereumChainId, selection.chainID)
            for (coin, pending, previousRevision, revision) in [
                (WalletCoin.ethereum, pendingEthereum.handle, before.version.revisions.ethereum, after.version.revisions.ethereum),
                (WalletCoin.solana, pendingSolana.handle, before.version.revisions.solana, after.version.revisions.solana),
            ] {
                if selection.changed == coin {
                    XCTAssertGreaterThan(revision, previousRevision)
                    let delivery = try await deliveredAuthority(pending)
                    XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
                } else {
                    XCTAssertEqual(revision, previousRevision)
                    guard case .found(let snapshot) = await bridge.load(handle: pending) else { throw Failure.expectedValue }
                    XCTAssertEqual(snapshot.phase, .queued)
                    let current = await bridge.authorityIsCurrent(handle: pending)
                    XCTAssertTrue(current)
                    let rejected = await bridge.reject(handle: pending)
                    XCTAssertEqual(rejected, .persisted)
                }
            }
            let acknowledged = await bridge.acknowledgeResponse(handle: handle, configurationKey: manual.request.configurationKey, access: .worker)
            XCTAssertEqual(acknowledged, .persisted)
        }
    }

    @MainActor
    func testManualSwitchPreservesExactDuplicateWalletGrantsAfterReload() async throws {
        let ethereum = WalletAccountDescriptor(walletID: "second-wallet", coin: .ethereum,
            normalizedAddress: authorityTestAccount().normalizedAddress, derivationPath: "m/44'/60'/0'/0/0")
        let solana = WalletAccountDescriptor(walletID: "second-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let granted = [ethereum, solana]
        let duplicates = granted.map {
            WalletAccountDescriptor(walletID: "first-wallet", account: $0.account)
        }
        let descriptors = duplicates + granted
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: try WalletAccountCatalog(accounts: descriptors).canonicalData()),
            orderedAccounts: descriptors.map(\.specificAccount)
        )
        _ = try await grantAuthority(ethereum, id: 68_110)
        _ = try await grantAuthority(solana, id: 68_111)
        let processor = requestProcessorForTesting()

        for (id, chainID) in [(68_112, "0x1"), (68_113, "0xa")] {
            let authority = try await removalSnapshot()
            let manual = try makeManualFixture(id: id, enqueueAttempt: attempt(for: id))
            let handle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
            let testClock = try XCTUnwrap(clock)
            bridge = makeBridge(clock: { testClock.date })
            guard case .found(let snapshot) = await bridge.load(handle: handle),
                  let binding = snapshot.requestBinding,
                  case .approval(let intent) = prepareRequestSynchronouslyForTesting(processor, binding: binding, catalog: catalog),
                  case .switchAccount(let action) = intent.action else {
                return XCTFail("Expected the persisted manual switch")
            }
            let context = try XCTUnwrap(binding.request.accountSelectionContext)
            XCTAssertEqual(context, .init(authority: authority))
            XCTAssertEqual(context.connectedAccounts, granted)
            XCTAssertEqual(context.initiallyConnectedProviders, [.ethereum, .solana])
            XCTAssertEqual(Set(action.selectedAccounts.map {
                WalletAccountDescriptor(walletID: $0.walletId, account: $0.account)
            }), Set(granted))
            let missingGrantedAccounts = WalletReviewCatalog(
                identity: catalog.identity, orderedAccounts: duplicates.map(\.specificAccount)
            )
            guard case .approval(let unavailableIntent) = prepareRequestSynchronouslyForTesting(processor, binding: binding, catalog: missingGrantedAccounts),
                  case .switchAccount(let unavailable) = unavailableIntent.action else {
                return XCTFail("Expected manual selection without the granted wallets")
            }
            XCTAssertTrue(unavailable.selectedAccounts.isEmpty)

            let decision = DappApprovalDecision.accountSelection(.init(
                accounts: action.selectedAccounts.map {
                    WalletAccountDescriptor(walletID: $0.walletId, account: $0.account)
                },
                ethereumNetwork: AuthorityTestNetworks.withChainIdHex(chainID)
            ))
            let approval = try resolvedApprovalForTesting(
                snapshot: snapshot, action: .switchAccount(action), decision: decision,
                accounts: catalog.orderedAccounts, approvedAt: clock.date
            )
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            guard claim.adoptForExecution(),
                  case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval),
                  case .completed(let result) = await processor.execute(permit: permit, signer: nil) else {
                return XCTFail("Expected the approved account selection")
            }
            let completion = await bridge.complete(permit: permit, result: result)
            XCTAssertEqual(completion, .persisted)
            let current = try await removalSnapshot()
            XCTAssertEqual(current.ethereumAccount, ethereum)
            XCTAssertEqual(current.solanaAccount, solana)
            XCTAssertEqual(current.ethereumChainId, chainID)
            let acknowledged = await bridge.acknowledgeResponse(handle: handle, configurationKey: binding.request.configurationKey, access: .worker)
            XCTAssertEqual(acknowledged, .persisted)
        }

        let beforeRemoval = try await removalSnapshot()
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "first-wallet")) {}
        let afterRemoval = try await removalSnapshot()
        XCTAssertEqual(afterRemoval.version, beforeRemoval.version)
        XCTAssertEqual(afterRemoval.ethereumAccount, ethereum)
        XCTAssertEqual(afterRemoval.solanaAccount, solana)
    }

    func testLocalFilePermissionsRememberOnlyTheProfileScopedPathDigest() async throws {
        let file = "file:///Users/example/Private%20dapp/index.html"
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 64_059, host: file)
        let store = removalStore()
        let access = NativeRequestContext.ResponseAccess.document(testDocumentIdentity)
        XCTAssertEqual(store.delivery.releaseResponse(handle: grant.handle, configurationKey: file, access: access), .persisted)
        guard case .snapshot(let remembered) = store.configurationSnapshot(configurationKey: file, profileIdentifier: nil),
              case .snapshot(let other) = store.configurationSnapshot(
                configurationKey: "file:///Users/example/Other/index.html", profileIdentifier: nil),
              case .snapshot(let separate) = store.configurationSnapshot(configurationKey: file, profileIdentifier: UUID())
        else { throw Failure.expectedValue }
        XCTAssertEqual(remembered.ethereumAccount, account)
        XCTAssertNil(other.ethereumAccount)
        XCTAssertNil(separate.ethereumAccount)
        XCTAssertNotEqual(remembered.version.context, separate.version.context)
        XCTAssertNil(try Data(contentsOf: defaultProfileURL).range(of: Data(file.utf8)))
        let disconnect = attempt(for: 64_059)
        for _ in 0..<2 {
            guard case .revoked(let disconnected) = removalStore().revoke(
                configurationKey: file, provider: .ethereum, attempt: disconnect,
                expected: remembered.version, profileIdentifier: nil
            ) else { throw Failure.expectedValue }
            XCTAssertNil(disconnected.ethereumAccount)
        }
        XCTAssertNil(try Data(contentsOf: defaultProfileURL).range(of: Data(file.utf8)))
        let notifications = try XCTUnwrap(store.takeNotifications(cycleToken: attempt(for: 64_060)))
        XCTAssertEqual(notifications.map(\.configurationKey), ["local-files"])
    }

    func testLocalFileRepairAndWalletRemovalCoalesceRefreshesAcrossFiles() async throws {
        let files = ["file:///tmp/left/site.html", "file:///tmp/right/site.html"]
        let store = networkRepairStore()
        let account = authorityTestAccount()
        for (index, file) in files.enumerated() {
            let grant = try await grantAuthority(account, id: 64_057 + index, host: file, chainId: "0xa")
            XCTAssertEqual(store.delivery.releaseResponse(handle: grant.handle, configurationKey: file,
                                                    access: .document(testDocumentIdentity)), .persisted)
        }
        func checkRefresh() throws {
            let notifications = try XCTUnwrap(store.takeNotifications())
            XCTAssertEqual(notifications.map(\.configurationKey), ["local-files"])
            XCTAssertEqual(store.acknowledgeConfigurationNotifications(notifications.map(\.token), profileIdentifier: nil), .persisted)
            let profile = try Data(contentsOf: defaultProfileURL)
            for file in files { XCTAssertNil(profile.range(of: Data(file.utf8))) }
        }
        try checkRefresh()
        try store.performCustomNetworkRecovery { try $0() }
        for file in files {
            guard case .snapshot(let restored) = store.configurationSnapshot(configurationKey: file, profileIdentifier: nil)
            else { throw Failure.expectedValue }
            XCTAssertEqual(restored.ethereumAccount, account)
            XCTAssertEqual(restored.ethereumChainId, "0x1")
        }
        try checkRefresh()
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        for file in files {
            guard case .snapshot(let revoked) = store.configurationSnapshot(configurationKey: file, profileIdentifier: nil)
            else { throw Failure.expectedValue }
            XCTAssertNil(revoked.ethereumAccount)
        }
        try checkRefresh()
    }

    func testLocalFileRevocationsAndNetworkResetsInvalidateOnlyAffectedSwitches() async throws {
        let removed = authorityTestAccount()
        let retained = WalletAccountDescriptor(walletID: "retained-wallet", coin: .ethereum,
            normalizedAddress: "0x0000000000000000000000000000000000000043", derivationPath: removed.derivationPath)
        let store = networkRepairStore()
        let cases: [(account: WalletAccountDescriptor, chain: String, expected: ExtensionBridge.ResponseStatusResult)] = [
            (removed, "0x1", .ready), (retained, "0xa", .ready), (retained, "0x1", .pending),
            (removed, "0x1", .ready), (retained, "0xa", .ready)
        ]
        var requests = [(file: String, grant: RequestHandle, pending: RequestHandle)]()
        for (index, item) in cases.enumerated() {
            let file = "file:///tmp/site-\(index)/index.html"
            let grant = try await grantAuthority(item.account, id: 64_100 + index, host: file, chainId: item.chain)
            let template = try makeFixture(id: 64_110 + index, name: "switchEthereumChain", host: file, configurationKey: file)
            var raw = template.ingress.canonicalPayload.json
            raw["body"] = ["address": item.account.normalizedAddress, "chainId": item.chain, "object": ["chainId": "0xa4b1"]]
            let fixture = try authorityFixture(raw)
            let pending = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            requests.append((file, grant.handle, pending))
        }
        let claim = try approvalClaim(await bridge.claim(handle: requests[0].pending))
        defer { claim.releaseUnapproved() }
        try store.withRevokedWalletAuthority(matching: .wallet(id: removed.walletID)) {}
        try store.performCustomNetworkRecovery { try $0() }
        guard case .snapshot = store.configurationSnapshot(configurationKey: requests[0].file, profileIdentifier: nil)
        else { throw Failure.expectedValue }
        for (request, item) in zip(requests, cases) {
            XCTAssertEqual(store.delivery.responseStatus(handle: request.pending, configurationKey: request.file,
                                                access: .document(testDocumentIdentity)), item.expected, request.file)
        }
        for (request, item) in zip(requests, cases) {
            let grant = try await deliveredAuthority(request.grant)
            XCTAssertEqual(grant.response["result"] as? [String], [item.account.normalizedAddress])
            if item.expected == .ready {
                let rejected = try await deliveredAuthority(request.pending)
                XCTAssertEqual((rejected.response["error"] as? [String: Any])?["code"] as? Int, 4100)
            }
        }
    }

    func testLocalFileRecordCannotUseAnotherFilesAuthorityContext() async throws {
        let file = "file:///tmp/first/site.html"
        let other = "file:///tmp/second/site.html"
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 64_120, host: file)
        _ = try await grantAuthority(account, id: 64_121, host: other)
        let otherContext = try authorityVersion(other).context
        try mutateFirstStoredRecord { record in
            var authority = try XCTUnwrap(record["authority"] as? [String: Any])
            authority["context"] = otherContext
            record["authority"] = authority
        }
        let damaged = try Data(contentsOf: defaultProfileURL)
        let store = removalStore()
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        guard case .unavailable = store.configurationSnapshot(configurationKey: file, profileIdentifier: nil)
        else { return XCTFail("Expected the mismatched context to fail validation") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), damaged)
    }

    func testNativeAuthorityRejectsClientInventedGrantsAndRevisions() async throws {
        let template = try makeFixture(id: 60_001)
        var object = template.ingress.canonicalPayload.json
        object["name"] = "signPersonalMessage"
        let unauthorized = try authorityFixture(object)
        guard case .unauthorized = await bridge.enqueue(ingress: unauthorized.ingress, profileIdentifier: nil) else {
            return XCTFail("Disconnected origin cannot request a signature")
        }
        var authority = template.ingress.authority.json
        authority["revisions"] = ["ethereum": 7, "solana": 0]
        object["name"] = "requestAccounts"
        object["authority"] = authority
        let forged = try authorityFixture(object)
        guard case .unauthorized = await bridge.enqueue(ingress: forged.ingress, profileIdentifier: nil) else {
            return XCTFail("Client revisions cannot create authority")
        }
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: template.request.configurationKey, profileIdentifier: nil) else {
            return XCTFail("Expected authority")
        }
        XCTAssertEqual(current.version.revisions.ethereum, 0)
        XCTAssertNil(current.ethereumAccount)
    }

    func testNativeGrantCommitIsAtomicAndReplayNeverRestoresRevokedAccount() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 60_010)
        let first = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(first.state["ethereum"] as? [String: String], ["address": account.normalizedAddress, "chainId": "0x1"])
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: grant.request.configurationKey, profileIdentifier: nil),
              case .revoked(let revoked) = await bridge.revoke(configurationKey: grant.request.configurationKey,
                provider: .ethereum, attempt: attempt(for: 60_011), expected: current.version, profileIdentifier: nil) else {
            return XCTFail("Expected native revocation")
        }
        XCTAssertNil(revoked.ethereumAccount)
        XCTAssertGreaterThan(revoked.version.revisions.ethereum, current.version.revisions.ethereum)
        let replay = try await deliveredAuthority(grant.handle)
        XCTAssertEqual((replay.state["ethereum"] as? [String: String])?["address"], "")
        XCTAssertEqual(replay.response["result"] as? [String], [account.normalizedAddress])
        guard case .revoked(let repeated) = await bridge.revoke(configurationKey: grant.request.configurationKey,
            provider: .ethereum, attempt: attempt(for: 60_011), expected: current.version, profileIdentifier: nil) else {
            return XCTFail("Expected replayed revocation")
        }
        XCTAssertEqual(repeated.version, revoked.version)
    }

    @MainActor
    func testRevocationAbortsClaimBeforeSignatureCommitButRetainsBroadcastCheckpoint() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_020)
        let first = try await admittedSigning(account, id: 60_021)
        let firstClaim = try approvalClaim(await bridge.claim(handle: first.handle))
        XCTAssertEqual(firstClaim.executionDeadline, clock.date.addingTimeInterval(150))
        let firstPermit = try await reviewedExecution(firstClaim)
        let broadcast = try await admittedBroadcast(account, id: 60_022)
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let broadcastPermit = try await reviewedExecution(broadcastClaim)
        _ = broadcastPermit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: first.request.configurationKey, profileIdentifier: nil),
              case .revoked = await bridge.revoke(configurationKey: first.request.configurationKey,
                provider: .ethereum, attempt: attempt(for: 60_023), expected: current.version, profileIdentifier: nil) else {
            return XCTFail("Expected revocation")
        }
        let isCurrent = await bridge.authorityIsCurrent(handle: first.handle)
        XCTAssertFalse(isCurrent)
        _ = await completeReviewedExecution(firstPermit, in: bridge)
        let firstDelivery = try await deliveredAuthority(first.handle)
        XCTAssertEqual((firstDelivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        let completed = await completeReviewedExecution(broadcastPermit, in: bridge)
        XCTAssertEqual(completed, .persisted)
        let broadcastDelivery = try await deliveredAuthority(broadcast.handle)
        XCTAssertEqual(broadcastDelivery.response["approvalCommitted"] as? Bool, true)
        XCTAssertEqual((broadcastDelivery.state["ethereum"] as? [String: String])?["address"], "")
    }

    func testUnpinnedConnectionsSurviveUnrelatedPermissionChanges() async throws {
        let ethereum = try makeFixture(id: 60_115, name: "requestAccounts", host: "new.example")
        var raw = ethereum.ingress.canonicalPayload.json
        raw["id"] = 60_116
        raw["enqueueAttempt"] = attempt(for: 60_116)
        raw["provider"] = "solana"
        raw["name"] = "connect"
        raw["body"] = ["publicKey": "", "object": [:]]
        let solana = try authorityFixture(raw)

        _ = try await grantAuthority(authorityTestAccount(), id: 60_117)
        let other = try await removalSnapshot()
        guard case .revoked = await bridge.revoke(
            configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: attempt(for: 60_118), expected: other.version, profileIdentifier: nil
        ) else { return XCTFail("Expected unrelated revocation") }

        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        let current = try await removalSnapshot(host: "new.example")
        XCTAssertEqual(current.version, ethereum.ingress.authority)
        XCTAssertNil((try storedProfile()["origins"] as? [String: Any])?["https://new.example"])
        for fixture in [ethereum, solana] {
            let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertTrue(admission.approvalRequired)
            let authorityCurrent = await bridge.authorityIsCurrent(handle: admission.handle)
            XCTAssertTrue(authorityCurrent)
        }
    }

    func testECRecoverSurvivesUnrelatedWatermarkAndLocalGrantChanges() async throws {
        let now = clock.date
        clock.setDate(clock.date.addingTimeInterval(-3_601))
        guard case .snapshot(let other) = await bridge.configurationSnapshot(
            configurationKey: "https://other.example", profileIdentifier: nil
        ), case .revoked = await bridge.revoke(configurationKey: "https://other.example", provider: .ethereum,
            attempt: attempt(for: 60_112), expected: other.version, profileIdentifier: nil)
        else { return XCTFail("Expected unrelated revocation") }
        clock.setDate(now)
        let first = try makeFixture(id: 60_110)
        let second = try makeFixture(id: 60_111)
        await bridge.performMaintenance(profileIdentifier: nil)
        var profile = try storedProfile()
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        let unused = try XCTUnwrap(origins["https://other.example"])
        for index in 0..<(ExtensionRequestProfile.maximumOrigins - origins.count) {
            origins["https://unused-\(index).example"] = unused
        }
        profile["origins"] = origins
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: defaultProfileURL, options: .atomic)
        let incoming = try makeFixture(id: 60_119, name: "requestAccounts", host: "new.example")
        _ = try accepted(await bridge.enqueue(ingress: incoming.ingress, profileIdentifier: nil))
        guard case .snapshot(let advanced) = await bridge.configurationSnapshot(
            configurationKey: first.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unrelated authority advance") }
        XCTAssertGreaterThan(advanced.version.revisions.ethereum, first.ingress.authority.revisions.ethereum)
        let firstHandle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
        let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: nil)).handle
        let firstClaim = try approvalClaim(await bridge.claim(handle: firstHandle))
        XCTAssertTrue(firstClaim.adoptForExecution())

        let grant = try await grantAuthority(authorityTestAccount(), id: 60_113)
        let secondClaim = try approvalClaim(await bridge.claim(handle: secondHandle))
        XCTAssertTrue(secondClaim.adoptForExecution())
        guard case .snapshot(let granted) = await bridge.configurationSnapshot(
            configurationKey: grant.request.configurationKey, profileIdentifier: nil
        ), case .revoked = await bridge.revoke(configurationKey: grant.request.configurationKey, provider: .ethereum,
            attempt: attempt(for: 60_114), expected: granted.version, profileIdentifier: nil) else {
            return XCTFail("Expected local grant revocation")
        }
        for (fixture, handle, permit) in [(first, firstHandle, firstClaim), (second, secondHandle, secondClaim)] {
            let authorityCurrent = await bridge.authorityIsCurrent(handle: handle)
            XCTAssertTrue(authorityCurrent)
            let completion = await bridge.complete(claim: permit, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(completion, .persisted)
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response["kind"] as? String, "result")
        }
    }

    func testECRecoverStillRejectsForeignOriginAndProfileContexts() async throws {
        let fixture = try makeFixture(id: 60_120)
        guard case .snapshot(let other) = await bridge.configurationSnapshot(
            configurationKey: "https://other.example", profileIdentifier: nil
        ) else { return XCTFail("Expected other origin authority") }
        var raw = fixture.ingress.canonicalPayload.json
        raw["authority"] = other.version.json
        let wrongOrigin = try authorityFixture(raw)
        guard case .unauthorized = await bridge.enqueue(ingress: wrongOrigin.ingress, profileIdentifier: nil),
              case .unauthorized = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: UUID()) else {
            return XCTFail("Permission-free requests must retain origin and profile binding")
        }
    }

    func testExpiredMutationReceiptsPreserveRevocationsAndProfileEpoch() async throws {
        for (index, provider) in [InpageProvider.ethereum, .solana].enumerated() {
            let id = 60_040 + index * 10
            let fixture = try makeConnectionFixture(id: id, provider: provider, host: "revoked-\(index).example")
            let origin = fixture.request.configurationKey
            let before = fixture.ingress.authority
            guard case .revoked(let revoked) = await bridge.revoke(configurationKey: origin, provider: provider,
                attempt: attempt(for: id + 1), expected: before, profileIdentifier: nil) else { return XCTFail("Expected revoke") }
            clock.setDate(clock.date.addingTimeInterval(3_601))
            await bridge.performMaintenance(profileIdentifier: nil)
            guard case .snapshot(let retained) = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
                return XCTFail("Expected retained revocation authority")
            }
            XCTAssertNotNil(retained.version.ethereumNonceEpoch)
            XCTAssertEqual(revoked.version, RequestAuthorityVersion(
                context: retained.version.context, revisions: retained.version.revisions
            ))
            XCTAssertEqual(retained.version.context, before.context)
            let profile = try storedProfile()
            XCTAssertNotNil((profile["origins"] as? [String: Any])?[origin])
            XCTAssertEqual((profile["mutationReceipts"] as? [Any])?.count, 0)
            var raw = fixture.ingress.canonicalPayload.json
            raw["id"] = id + 2
            raw["enqueueAttempt"] = attempt(for: id + 2)
            raw["admissionDeadline"] = Int(clock.date.addingTimeInterval(ExtensionBridge.requestTTL).timeIntervalSince1970 * 1_000)
            let stale = try authorityFixture(raw)
            guard case .unauthorized = await bridge.enqueue(ingress: stale.ingress, profileIdentifier: nil) else {
                return XCTFail("Receipt expiry must not revive pre-revocation authority")
            }
            guard case .stale = await bridge.revoke(configurationKey: origin, provider: provider,
                attempt: attempt(for: id + 1), expected: before, profileIdentifier: nil) else {
                return XCTFail("An expired receipt cannot make an old revoke fresh again")
            }
        }
    }

    func testPinnedOriginDoesNotDriftWhenOtherOriginAdvancesWatermark() async throws {
        let fixture = try makeFixture(id: 60_050, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .snapshot(let other) = await bridge.configurationSnapshot(configurationKey: "https://other.example", profileIdentifier: nil),
              case .revoked = await bridge.revoke(configurationKey: "https://other.example", provider: .solana,
                attempt: attempt(for: 60_051), expected: other.version, profileIdentifier: nil) else {
            return XCTFail("Expected unrelated revocation")
        }
        let authorityCurrent = await bridge.authorityIsCurrent(handle: handle)
        XCTAssertTrue(authorityCurrent)
        let pinnedClaim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertEqual(pinnedClaim.executionDeadline, clock.date.addingTimeInterval(150))
    }

    func testBoundedRevocationReceiptsCannotReplayAcrossLaterGrant() async throws {
        let origin = "https://wallet.example"
        guard case .snapshot(let initial) = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            return XCTFail("Expected initial authority")
        }
        var current = initial
        for id in 61_000...61_256 {
            guard case .revoked(let next) = await bridge.revoke(configurationKey: origin, provider: .ethereum,
                attempt: attempt(for: id), expected: current.version, profileIdentifier: nil) else {
                return XCTFail("Expected durable revocation")
            }
            current = next
        }
        XCTAssertEqual((try storedProfile()["mutationReceipts"] as? [Any])?.count, 256)
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_300)
        guard case .stale(let unchanged) = await bridge.revoke(configurationKey: origin, provider: .ethereum,
            attempt: attempt(for: 61_000), expected: initial.version, profileIdentifier: nil) else {
            return XCTFail("An evicted receipt must not authorize replay against a newer grant")
        }
        XCTAssertEqual(unchanged.ethereumAccount, account)
    }
}

// ∅ 2026 lil org

import CryptoKit
import Foundation
import Synchronization
import XCTest
import Darwin
@testable import WalletAuthority
@testable import WalletFlows
import WalletDomain
import WalletRuntimeTestSupport

private func storedRequestNativeOwner(runtime: UUID = UUID()) -> NativeDeliveryOwner {
    NativeDeliveryOwner(
        runtimeInstanceIdentifier: runtime,
        processIdentifier: 42,
        processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
        bundleURL: URL(fileURLWithPath: "/tmp/Big Wallet.app"),
        marketingVersion: "1.0.99",
        buildVersion: "148"
    )!
}

final class ExtensionBridgeStoredRequestTests: XCTestCase {
    private enum Failure: Error { case expectedValue, injectedWrite }


    private struct Fixture {
        let request: SafariRequest
        let ingress: ExtensionBridge.Ingress
    }

    private var rootURL: URL!
    private var clock: TestClock!
    private var bridge: ExtensionBridge!
    private var configurationUptime: (@Sendable () -> TimeInterval)?
    private let nativeClaimConsents = LockedTestValue([(claim: ExtensionBridge.ApprovalClaim, consent: ReviewConsent)]())

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "extension-bridge-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        clock = TestClock()
        let testClock = clock!
        bridge = makeBridge(clock: { testClock.date })
    }

    override func tearDownWithError() throws {
        nativeClaimConsents.value = []
        try? FileManager.default.removeItem(at: rootURL)
        bridge = nil
        clock = nil
        rootURL = nil
        try super.tearDownWithError()
    }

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
                clock.setDate(clock.date.addingTimeInterval(3_601))
                let otherProcess = makeBridge(clock: { [clock = clock!] in clock.date })
                if separateMaintenance { await otherProcess.performMaintenance(profileIdentifier: nil) }
                var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: initial.ingress.canonicalData) as? [String: Any])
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

    func testMalformedPermissionsDisconnectWholeProfileAndPermitReconnection() async throws {
        let account = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: account.walletID, coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(account, id: 64_000, chainId: "0xa")
        _ = try await grantAuthority(solana, id: 64_001)
        _ = try await grantAuthority(account, id: 64_002, host: "healthy.example", chainId: "0xa")
        _ = try await grantAuthority(account, id: 64_005, host: "second.example")
        let otherProfile = UUID()
        _ = try await grantAuthority(account, id: 64_003, profileIdentifier: otherProfile)
        let before = try await removalSnapshot()
        let secondBefore = try await removalSnapshot(host: "second.example")
        let healthy = try await removalSnapshot(host: "healthy.example")
        let otherProfileData = try Data(contentsOf: profileURL(otherProfile))
        let originalData = try Data(contentsOf: defaultProfileURL)
        let original = try storedProfile()
        let origins = try XCTUnwrap(original["origins"] as? [String: Any])
        let originalOrigin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
        let originalSequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        var malformedValues: [Any] = ["unreadable permissions", ["unknown": true]]
        for (key, value): (String, Any) in [
            ("ethereumAccount", "invalid account"),
            ("solanaAccount", ["walletID": "incomplete"]),
            ("ethereumChainId", "0X1"),
            ("revisions", ["ethereum": -1, "solana": 0]),
            ("revisions", ["ethereum": originalSequence + 1, "solana": 0]),
        ] {
            var origin = originalOrigin
            origin[key] = value
            malformedValues.append(origin)
        }

        for (index, value) in malformedValues.enumerated() {
            try originalData.write(to: defaultProfileURL, options: .atomic)
            try mutateStoredPermissions {
                $0["https://wallet.example"] = value
                $0["https://second.example"] = ["unknown": true]
            }
            if index % 3 == 1 {
                guard case .available = await bridge.list(profileIdentifier: nil) else {
                    return XCTFail("Request listing must recover incompatible permissions")
                }
            } else if index % 3 == 2 {
                await bridge.performMaintenance(profileIdentifier: nil)
                let maintained = try XCTUnwrap(storedProfile()["origins"] as? [String: Any])
                let origin = try XCTUnwrap(maintained["https://wallet.example"] as? [String: Any])
                XCTAssertNil(origin["ethereumAccount"])
            }
            let recovered = try await removalSnapshot()
            XCTAssertNil(recovered.ethereumAccount)
            XCTAssertNil(recovered.solanaAccount)
            XCTAssertEqual(recovered.ethereumChainId, "0x1")
            XCTAssertEqual(recovered.version.context, before.version.context)
            XCTAssertGreaterThan(recovered.version.revisions.ethereum, originalSequence)
            XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
            let secondRecovered = try await removalSnapshot(host: "second.example")
            XCTAssertNil(secondRecovered.ethereumAccount)
            XCTAssertEqual(secondRecovered.version.context, secondBefore.version.context)
            XCTAssertEqual(secondRecovered.version.revisions, recovered.version.revisions)
            let retained = try await removalSnapshot(host: "healthy.example")
            XCTAssertNil(retained.ethereumAccount)
            XCTAssertEqual(retained.ethereumChainId, "0x1")
            XCTAssertEqual(retained.version.context, healthy.version.context)
            XCTAssertEqual(retained.version.revisions, recovered.version.revisions)
            XCTAssertEqual(try Data(contentsOf: profileURL(otherProfile)), otherProfileData)
            let repeated = try await removalSnapshot()
            XCTAssertEqual(repeated.version, recovered.version)
        }

        _ = try await grantAuthority(account, id: 64_004)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        XCTAssertNil(reconnected.solanaAccount)
    }

    func testDecimalDictionaryRevisionTriggersPermissionRecoveryAfterRestart() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 64_020, chainId: "0xa")
        let before = try await removalSnapshot()
        XCTAssertEqual(before.ethereumAccount, account)
        let encoded = try PropertyListEncoder().encode(Decimal(before.version.revisions.ethereum))
        var decimal = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: encoded, options: [], format: nil
        ) as? [String: Any])
        decimal["unexpected"] = ["ignored": true]
        try mutateStoredPermissions { origins in
            var origin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
            var revisions = try XCTUnwrap(origin["revisions"] as? [String: Any])
            revisions["ethereum"] = decimal
            origin["revisions"] = revisions
            origins["https://wallet.example"] = origin
        }

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .snapshot(let recovered) = await observer.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("Expected malformed revision recovery") }
        XCTAssertNil(recovered.ethereumAccount)
        XCTAssertNil(recovered.solanaAccount)
        XCTAssertEqual(recovered.ethereumChainId, "0x1")
        XCTAssertEqual(recovered.version.context, before.version.context)
        XCTAssertGreaterThan(recovered.version.revisions.ethereum, before.version.revisions.ethereum)
        XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
        let origins = try XCTUnwrap(storedProfile()["origins"] as? [String: Any])
        let origin = try XCTUnwrap(origins["https://wallet.example"] as? [String: Any])
        let revisions = try XCTUnwrap(origin["revisions"] as? [String: Int])
        XCTAssertEqual(revisions["ethereum"], recovered.version.revisions.ethereum)
    }

    func testPermissionRecoveryDiscardsInvalidKeysMissingOriginsAndOversizedMaps() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_060)
        let original = try storedProfile()
        let sequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        let originalOrigins = try XCTUnwrap(original["origins"] as? [String: Any])
        let origin = try XCTUnwrap(originalOrigins["https://wallet.example"])
        var invalidKey = originalOrigins
        invalidKey["not an origin"] = origin
        var excessiveCount = Dictionary(uniqueKeysWithValues: (0...ExtensionRequestProfile.maximumOrigins).map {
            ("https://site-\($0).example", origin)
        })
        excessiveCount["https://wallet.example"] = origin
        var largeOrigins = Dictionary(uniqueKeysWithValues: (0..<400).map { index in
            let component = String(repeating: "%E4%B8%AD", count: 26)
            let key = "file:///tmp/\(index)/" + Array(repeating: component, count: 12).joined(separator: "/")
            XCTAssertTrue(ExtensionRequestProfile.validConfigurationKey(key))
            return (key, origin)
        })
        largeOrigins["https://wallet.example"] = origin
        let largeData = try PropertyListSerialization.data(fromPropertyList: largeOrigins, format: .binary, options: 0)
        XCTAssertGreaterThan(largeData.count, ExtensionRequestProfile.maximumAuthorityBytes)

        for origins in [invalidKey, [:], excessiveCount, largeOrigins] {
            var profile = original
            profile["origins"] = origins
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            XCTAssertLessThan(data.count, ExtensionRequestProfile.maximumProfileBytes)
            try data.write(to: defaultProfileURL, options: .atomic)
            let recovered = try await removalSnapshot()
            XCTAssertNil(recovered.ethereumAccount)
            XCTAssertEqual(recovered.version.revisions.ethereum, sequence + 1)
            XCTAssertEqual(recovered.version.revisions.solana, sequence + 1)
            let persisted = try storedProfile()
            XCTAssertEqual((persisted["origins"] as? [String: Any])?.count, 1)
            XCTAssertEqual(persisted["reclaimedAuthorityRevision"] as? Int, sequence + 1)
            let repeated = try await removalSnapshot()
            XCTAssertEqual(repeated.version, recovered.version)
        }
    }

    func testPermissionRecoveryRejectsFutureRecordRevisionsAndExhaustedSequence() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_070)
        let original = try storedProfile()
        let sequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        for exhausted in [false, true] {
            var profile = original
            profile["origins"] = "corrupt permissions"
            if exhausted {
                profile["authoritySequence"] = ExtensionRequestProfile.maximumRevision
            } else {
                var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                var authority = try XCTUnwrap(records[0]["authority"] as? [String: Any])
                authority["revisions"] = ["ethereum": sequence + 1, "solana": sequence]
                records[0]["authority"] = authority
                profile["records"] = records
            }
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: defaultProfileURL, options: .atomic)
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testPermissionRecoveryPreservesDisconnectReceiptsAndRejectsDamagedReceipts() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_080)
        _ = try await grantAuthority(authorityTestAccount(), id: 64_081, host: "healthy.example")
        let authority = try await removalSnapshot()
        let attempt = attempt(for: 64_082)
        guard case .revoked = await bridge.revoke(configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: attempt, expected: authority.version, profileIdentifier: nil) else {
            return XCTFail("Expected disconnect receipt")
        }
        let original = try storedProfile()
        let receipts = try XCTUnwrap(original["mutationReceipts"] as? [[String: Any]])
        try mutateStoredPermissions { $0["https://healthy.example"] = "corrupt permissions" }
        let recovered = try await removalSnapshot()
        let healthy = try await removalSnapshot(host: "healthy.example")
        XCTAssertNil(healthy.ethereumAccount)
        let retainedReceipts = try XCTUnwrap(storedProfile()["mutationReceipts"] as? [[String: Any]])
        XCTAssertTrue(NSArray(array: receipts).isEqual(to: retainedReceipts))
        guard case .revoked(let replayed) = await bridge.revoke(configurationKey: "https://wallet.example", provider: .ethereum,
            attempt: attempt, expected: authority.version, profileIdentifier: nil) else {
            return XCTFail("Expected receipt replay after reset")
        }
        XCTAssertEqual(replayed.version, recovered.version)
        XCTAssertNil(replayed.ethereumAccount)

        for malformed: Any in ["corrupt receipts", receipts + receipts] {
            var profile = original
            profile["origins"] = "corrupt permissions"
            profile["mutationReceipts"] = malformed
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: defaultProfileURL, options: .atomic)
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testIncompatiblePermissionContainerDisconnectsAllOriginsWithoutDiscardingRequestHistory() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 64_050)
        _ = try await grantAuthority(account, id: 64_051, host: "second.example")
        let completed = try makeFixture(id: 64_052)
        let completedHandle = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil)).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: immediateResolution(for: completed.request))
        XCTAssertEqual(completion, .persisted)
        let before = try await removalSnapshot()
        let secondBefore = try await removalSnapshot(host: "second.example")
        let original = try storedProfile()
        let originalSequence = try XCTUnwrap(original["authoritySequence"] as? Int)
        let records = try XCTUnwrap(original["records"] as? [[String: Any]])
        let malformedContainers: [Any?] = [nil, "incompatible permissions", ["invalid", "container"]]

        for retainHistory in [true, false] {
            for container in malformedContainers {
                var profile = original
                profile["origins"] = container
                if !retainHistory { profile["records"] = [[String: Any]]() }
                try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                    .write(to: defaultProfileURL, options: .atomic)

                let recovered = try await removalSnapshot()
                let second = try await removalSnapshot(host: "second.example")
                XCTAssertNil(recovered.ethereumAccount)
                XCTAssertNil(second.ethereumAccount)
                XCTAssertEqual(recovered.version.context, before.version.context)
                XCTAssertEqual(second.version.context, secondBefore.version.context)
                XCTAssertGreaterThan(recovered.version.revisions.ethereum, originalSequence)
                XCTAssertEqual(recovered.version.revisions.solana, recovered.version.revisions.ethereum)
                XCTAssertEqual(second.version.revisions, recovered.version.revisions)
                let persisted = try storedProfile()
                XCTAssertEqual(persisted["authoritySequence"] as? Int, recovered.version.revisions.ethereum)
                let persistedRecords = try XCTUnwrap(persisted["records"] as? [[String: Any]])
                if retainHistory {
                    XCTAssertTrue(NSArray(array: records).isEqual(to: persistedRecords))
                    let replay = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil))
                    XCTAssertEqual(replay.handle, completedHandle)
                    XCTAssertFalse(replay.approvalRequired)
                    let delivery = try await deliveredAuthority(completedHandle)
                    XCTAssertEqual(delivery.response["result"] as? String, "0xsigned")
                    XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["address"], "")
                } else {
                    XCTAssertTrue(persistedRecords.isEmpty)
                    XCTAssertEqual((persisted["origins"] as? [String: Any])?.count, 0)
                }
                XCTAssertEqual(persisted["reclaimedAuthorityRevision"] as? Int, recovered.version.revisions.ethereum)
                let unknown = try await removalSnapshot(host: "unknown.example")
                XCTAssertEqual(unknown.version.revisions, recovered.version.revisions)
                let repeated = try await removalSnapshot()
                XCTAssertEqual(repeated.version, recovered.version)
            }
        }
    }

    @MainActor
    func testPermissionRecoveryFencesOutstandingApprovalsWithoutLosingBroadcastOrCompletedResponses() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 64_010)
        let completed = try makeFixture(id: 64_011)
        let completedHandle = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil)).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: immediateResolution(for: completed.request))
        XCTAssertEqual(completion, .persisted)
        let completedResponse = try await deliveredAuthority(completedHandle)
        let pending = try await admittedSigning(account, id: 64_012)
        let claimed = try await admittedSigning(account, id: 64_013)
        let claim = try approvalClaim(await bridge.claim(handle: claimed.handle))
        let permit = try await reviewedExecution(claim)
        let selection = try makeManualFixture(id: 64_014, enqueueAttempt: attempt(for: 64_014), latestConfigurations: [])
        let selectionHandle = try accepted(await bridge.enqueue(ingress: selection.ingress, profileIdentifier: nil)).handle
        let selectionClaim = try approvalClaim(await bridge.claim(handle: selectionHandle))
        let selectionPermit = try await reviewedExecution(selectionClaim, accounts: [account])
        let broadcast = try makeTransactionFixture(id: 64_015)
        let broadcastHandle = try accepted(await bridge.enqueue(ingress: broadcast.ingress, profileIdentifier: nil)).handle
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcastHandle))
        let broadcastPermit = try await reviewedExecution(broadcastClaim)
        _ = broadcastPermit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        _ = try await grantAuthority(account, id: 64_016, host: "healthy.example")
        let healthySigning = try makeFixture(id: 64_017, name: "signPersonalMessage", host: "healthy.example")
        let healthyHandle = try accepted(await bridge.enqueue(ingress: healthySigning.ingress, profileIdentifier: nil)).handle
        let recovery = try makeFixture(id: 64_018, host: "healthy.example")
        let recoveryHandle = try accepted(await bridge.enqueue(ingress: recovery.ingress, profileIdentifier: nil)).handle
        let liveBroadcast = try makeTransactionFixture(id: 64_019, host: "healthy.example")
        let liveHandle = try accepted(await bridge.enqueue(ingress: liveBroadcast.ingress, profileIdentifier: nil)).handle
        let liveClaim = try approvalClaim(await bridge.claim(handle: liveHandle))
        let livePermit = try await reviewedExecution(liveClaim, automaticNonce: "0x1")
        let liveCheckpoint = await prepareReviewedBroadcast(livePermit, in: bridge)
        XCTAssertEqual(liveCheckpoint, .persisted)
        let originalRecords = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        let originalCheckpoint = try XCTUnwrap(originalRecords.first { $0["id"] as? Int == broadcast.request.id })
        let originalCompleted = try XCTUnwrap(originalRecords.first { $0["id"] as? Int == completed.request.id })

        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let disconnected = try await removalSnapshot()
        XCTAssertNil(disconnected.ethereumAccount)
        for handle in [pending.handle, claimed.handle, selectionHandle, healthyHandle] {
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        let recoveredRecords = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        let retainedCheckpoint = try XCTUnwrap(recoveredRecords.first { $0["id"] as? Int == broadcast.request.id })
        let retainedCompleted = try XCTUnwrap(recoveredRecords.first { $0["id"] as? Int == completed.request.id })
        XCTAssertTrue(NSDictionary(dictionary: originalCheckpoint).isEqual(to: retainedCheckpoint))
        XCTAssertTrue(NSDictionary(dictionary: originalCompleted).isEqual(to: retainedCompleted))
        let liveLock = AuthorityFileLock(fileURL: operationLockURL(liveHandle))
        XCTAssertFalse(try liveLock.tryAcquireExisting())
        let liveCompletion = await completeReviewedExecution(livePermit, in: bridge)
        XCTAssertEqual(liveCompletion, .persisted)
        let liveResponse = try await deliveredAuthority(liveHandle)
        XCTAssertEqual(liveResponse.response as NSDictionary, livePermit.response.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(liveResponse.response["approvalCommitted"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(liveHandle).path))
        let recoveryCompletion = await bridge.completeImmediate(handle: recoveryHandle, resolution: immediateResolution(for: recovery.request))
        XCTAssertEqual(recoveryCompletion, .persisted)
        let recoveredAddress = try await deliveredAuthority(recoveryHandle)
        XCTAssertEqual(recoveredAddress.response["result"] as? String, "0xsigned")

        _ = await completeReviewedExecution(selectionPermit, in: bridge)
        _ = await completeReviewedExecution(permit, in: bridge)
        let stillDisconnected = try await removalSnapshot()
        XCTAssertNil(stillDisconnected.ethereumAccount)
        let completedReplay = try accepted(await bridge.enqueue(ingress: completed.ingress, profileIdentifier: nil))
        XCTAssertEqual(completedReplay.handle, completedHandle)
        XCTAssertFalse(completedReplay.approvalRequired)
        let retainedResponse = try await deliveredAuthority(completedHandle)
        XCTAssertTrue(NSDictionary(dictionary: completedResponse.response).isEqual(to: retainedResponse.response))
        let retainedGrant = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(retainedGrant.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual((retainedGrant.state["ethereum"] as? [String: String])?["address"], "")

        broadcastPermit.releaseLease()
        let deliveredBroadcast = try await deliveredAuthority(broadcastHandle)
        XCTAssertEqual((deliveredBroadcast.response["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual(deliveredBroadcast.response["approvalCommitted"] as? Bool, true)
        let broadcastReplay = try accepted(await bridge.enqueue(ingress: broadcast.ingress, profileIdentifier: nil))
        XCTAssertEqual(broadcastReplay.handle, broadcastHandle)
        XCTAssertFalse(broadcastReplay.approvalRequired)
    }

    func testPermissionRecoveryDoesNotPublishSnapshotWhenStorageIsUnavailable() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_020)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let corruptedData = try Data(contentsOf: defaultProfileURL)
        let writes = LockedTestValue(0)
        let unreadable = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in
            writes.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
                io.readSnapshot = { _, _ in .unavailable }
            })
        guard case .unavailable = await unreadable.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("Read failures must not fabricate disconnected authority") }
        XCTAssertEqual(writes.value, 0)
        let unwritable = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in
            writes.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
            })
        for _ in 0..<2 {
            guard case .unavailable = await unwritable.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Recovery must persist before returning disconnected authority") }
        }
        XCTAssertGreaterThan(writes.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), corruptedData)
        let recovered = try await removalSnapshot()
        XCTAssertNil(recovered.ethereumAccount)
    }

    func testPermissionRecoveryRequiresSynchronizationAfterAmbiguousPublication() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_030)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let corruptedData = try Data(contentsOf: defaultProfileURL)
        let synchronizations = LockedTestValue(0)
        for synchronizationSucceeds in [false, true] {
            try corruptedData.write(to: defaultProfileURL, options: .atomic)
            let observer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                try baseIO.replace(data, url)
                throw Failure.injectedWrite
            }
                    io.synchronizePublishedFile = { _ in
                synchronizations.withValue { $0 += 1 }
                if !synchronizationSucceeds { throw Failure.injectedWrite }
            }
            })
            let result = await observer.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil)
            if synchronizationSucceeds {
                guard case .snapshot(let recovered) = result else {
                    return XCTFail("Durable read-back should accept a published recovery")
                }
                XCTAssertNil(recovered.ethereumAccount)
            } else {
                guard case .unavailable = result else {
                    return XCTFail("An unsynchronized recovery must remain unavailable")
                }
            }
        }
        XCTAssertEqual(synchronizations.value, 2)
    }

    func testPermissionRecoveryDoesNotMaskUnsupportedEnvelopeOrDamagedRequestHistory() async throws {
        _ = try await grantAuthority(authorityTestAccount(), id: 64_040)
        let pending = try await admittedSigning(authorityTestAccount(), id: 64_041)
        try mutateStoredPermissions { $0["https://wallet.example"] = "incompatible permissions" }
        let original = try storedProfile()
        var invalidProfiles = [[String: Any]]()
        for (key, value): (String, Any) in [
            ("schemaVersion", Int.max),
            ("workflowVersion", Int.max),
            ("profileIdentifier", UUID().uuidString),
            ("authorityEpoch", "not-an-epoch"),
            ("reclaimedAuthorityRevision", -1),
            ("reclaimedAuthorityRevision", Int.max),
        ] {
            var profile = original
            profile[key] = value
            invalidProfiles.append(profile)
        }
        var missingRevision = original
        missingRevision.removeValue(forKey: "reclaimedAuthorityRevision")
        invalidProfiles.append(missingRevision)
        var invalidRecord = original
        var records = try XCTUnwrap(invalidRecord["records"] as? [[String: Any]])
        records[0]["requestFingerprint"] = "invalid transaction history"
        invalidRecord["records"] = records
        invalidProfiles.append(invalidRecord)
        var invalidPending = original
        var pendingRecords = try XCTUnwrap(original["records"] as? [[String: Any]])
        let pendingIndex = try XCTUnwrap(pendingRecords.firstIndex { $0["id"] as? Int == pending.handle.id })
        pendingRecords[pendingIndex]["requestFingerprint"] = Data(repeating: 0, count: 32)
        invalidPending["records"] = pendingRecords
        invalidProfiles.append(invalidPending)

        for profile in invalidProfiles {
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            try data.write(to: defaultProfileURL, options: .atomic)
            guard case .unavailable = await bridge.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Permission recovery cannot discard an invalid envelope or request history") }
            guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
                return XCTFail("Maintenance cannot repair an invalid envelope or request history")
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), data)
        }
    }

    func testNativeAuthorityRejectsClientInventedGrantsAndRevisions() async throws {
        let template = try makeFixture(id: 60_001)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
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

    @MainActor
    func testSameChainSwitchPreservesSigningClaimButChangedChainInvalidatesIt() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_100)
        let signing = try await admittedSigning(account, id: 60_101)
        let claim = try approvalClaim(await bridge.claim(handle: signing.handle))
        XCTAssertTrue(claim.adoptForExecution())
        guard case .snapshot(let original) = await bridge.configurationSnapshot(
            configurationKey: signing.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount]
        )
        var catalogReads = 0
        let admission = DappRequestAdmission(
            store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
                catalogReads += 1
                return catalog
            }
        )

        for (id, chainId) in [(60_102, "0x1"), (60_103, "0xa")] {
            let template = try makeFixture(id: id, name: "switchEthereumChain")
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
            raw["body"] = ["address": account.normalizedAddress, "chainId": chainId,
                           "object": ["chainId": chainId]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            let handle = enqueued.handle
            let unchanged = chainId == original.ethereumChainId
            XCTAssertEqual(enqueued.approvalRequired, !unchanged)
            let disposition = await admission.materialize(handle: handle)
            XCTAssertEqual(disposition, .responseReady)
            XCTAssertEqual(catalogReads, unchanged ? 0 : 1)
            if unchanged {
                let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
                XCTAssertEqual(replay.handle, handle)
                XCTAssertEqual(replay.admissionKind, .replay)
                XCTAssertFalse(replay.approvalRequired)
            }
            let delivery = try await deliveredAuthority(handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
            guard case .snapshot(let current) = await bridge.configurationSnapshot(
                configurationKey: signing.request.configurationKey, profileIdentifier: nil
            ), case .found(let storedSigning) = await bridge.load(handle: signing.handle) else {
                return XCTFail("Expected readable requests and authority")
            }
            let authorityCurrent = await bridge.authorityIsCurrent(handle: signing.handle)
            XCTAssertEqual(authorityCurrent, unchanged)
            XCTAssertEqual(storedSigning.phase, unchanged ? .approving : .responded)
            XCTAssertEqual(current.ethereumChainId, chainId)
            if unchanged {
                XCTAssertEqual(current.version, original.version)
            } else {
                XCTAssertGreaterThan(current.version.revisions.ethereum, original.version.revisions.ethereum)
            }
        }
        _ = await bridge.complete(claim: claim, resolution: immediateResolution(for: signing.request))
        let signingDelivery = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((signingDelivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testSameChainSwitchAdmissionsPreserveApprovalCapacityAndBounds() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_140)
        let original = try await removalSnapshot()
        var signingHandles = [RequestHandle]()
        for id in 60_141...60_143 {
            signingHandles.append(try await admittedSigning(account, id: id).handle)
        }
        func switching(_ id: Int, host: String = "wallet.example") throws -> Fixture {
            let template = try makeFixture(id: id, name: "switchEthereumChain", host: host)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
            raw["body"] = ["address": host == "wallet.example" ? account.normalizedAddress : "", "chainId": "0x1",
                           "object": ["chainId": "0x1"]]
            return try authorityFixture(raw)
        }
        for id in 60_150..<(60_150 + ExtensionBridge.maximumRetainedRequests + 2) {
            let fixture = try switching(id)
            let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        let first = try switching(60_180)
        let second = try switching(60_181)
        let firstBridge = try XCTUnwrap(bridge)
        let now = clock.date
        let secondBridge = makeBridge(clock: { now })
        async let firstResult = firstBridge.enqueue(ingress: first.ingress, profileIdentifier: nil)
        async let secondResult = secondBridge.enqueue(ingress: second.ingress, profileIdentifier: nil)
        let admissions = try await [accepted(firstResult), accepted(secondResult)]
        for admission in admissions {
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        for handle in signingHandles {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("Same-chain completions must retain pending approvals")
            }
            XCTAssertEqual(snapshot.phase, .queued)
        }
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(profile.records.filter(\.state.isActive).count, 3)
        let retainedBytes = try profile.records.map {
            try XCTUnwrap(ExtensionRequestProfile.retainedStorageBytes($0))
        }.reduce(0, +)
        XCTAssertLessThanOrEqual(retainedBytes, ExtensionBridge.maximumRetainedBytes)
        XCTAssertLessThanOrEqual(retainedBytes, ExtensionBridge.maximumRetainedBytesPerOrigin)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
        XCTAssertEqual(current.ethereumAccount, original.ethereumAccount)
        XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)

        _ = try await admittedSigning(account, id: 60_182)
        guard case .rejected = await bridge.enqueue(ingress: try switching(60_183).ingress, profileIdentifier: nil) else {
            return XCTFail("A full origin must keep its existing admission limit")
        }
        for id in 60_184...60_187 {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "other.example").ingress, profileIdentifier: nil
            ))
        }
        guard case .rejected = await bridge.enqueue(
            ingress: try switching(60_188, host: "available.example").ingress, profileIdentifier: nil
        ) else { return XCTFail("A full profile must keep its existing admission limit") }
    }

    @MainActor
    func testSameChainSwitchValidatesAddressWithoutReadingWalletCatalog() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_130)
        var catalogReads = 0
        let admission = DappRequestAdmission(store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
            catalogReads += 1
            return nil
        })
        let cases: [(host: String, address: String, unauthorized: Bool)] = [
            ("wallet.example", "0x0000000000000000000000000000000000000043", true),
            ("unconnected.example", account.normalizedAddress, true),
            ("wallet.example", account.normalizedAddress, false),
            ("wallet.example", "", false),
            ("unconnected.example", "", false),
        ]
        for (index, testCase) in cases.enumerated() {
            let original = try await removalSnapshot(host: testCase.host)
            let template = try makeFixture(id: 60_131 + index, name: "switchEthereumChain", host: testCase.host)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
            raw["body"] = ["address": testCase.address, "chainId": original.ethereumChainId,
                           "object": ["chainId": original.ethereumChainId]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertFalse(enqueued.approvalRequired)

            let disposition = await admission.materialize(handle: enqueued.handle)
            XCTAssertEqual(disposition, .responseReady)
            XCTAssertEqual(catalogReads, 0)
            guard case .found(let completed) = await bridge.load(handle: enqueued.handle) else {
                return XCTFail("Expected a completed same-chain switch")
            }
            XCTAssertEqual(completed.phase, .responded)
            let delivery = try await deliveredAuthority(enqueued.handle)
            if testCase.unauthorized {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, 4100)
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.providerNotReady])
                XCTAssertNil(delivery.response["result"])
            } else {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
            }

            let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, enqueued.handle)
            XCTAssertEqual(replay.admissionKind, .replay)
            XCTAssertFalse(replay.approvalRequired)
            let replayDisposition = await admission.materialize(handle: replay.handle)
            XCTAssertEqual(replayDisposition, .responseReady)
            XCTAssertEqual(catalogReads, 0)
            let repeatedDelivery = try await deliveredAuthority(replay.handle)
            XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
            let current = try await removalSnapshot(host: testCase.host)
            XCTAssertEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
            XCTAssertEqual(current.ethereumAccount, original.ethereumAccount)
        }
    }

    @MainActor
    func testSameChainSwitchRevalidatesCustomNetworkStorageBeforeResponding() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_104, chainId: "0xa")
        let original = try await removalSnapshot()
        let network = EthereumNetworkFromDapp(
            chainId: "0xa", rpcUrls: ["https://custom.example/rpc"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUS"), chainName: "Custom Network"
        )
        let networks = CustomNetworkSnapshot(records: [network])
        let storage = Mutex<CustomNetworkSnapshotLoadResult>(.loaded(networks))
        let cache = CustomNetworkCache(loader: { storage.withLock { $0 } })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let admissionLookups = LockedTestValue(0)
        bridge = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: rootURL),
                ethereumNetworkResolver: { chainId in
                    admissionLookups.increment()
                    return resolver.approvalResolution(chainId: chainId)
                },
                resolveImmediate: { resolution, request in
                    resolution.response(for: request, networkResolver: resolver.resolution)
                }
            )
        ))
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { resolver.approvalResolution(chainId: $0) })
        let admission = DappRequestAdmission(store: bridge, requestProcessor: processor, reviewCatalog: {
            XCTFail("A same-chain switch must not need access to wallets")
            return nil
        })
        let cases: [(CustomNetworkSnapshotLoadResult, Int?)] = [
            (.loaded(networks), nil),
            (.corrupt(recovered: networks), nil),
            (.corrupt(recovered: .empty), ProviderResponseError.internalErrorCode),
            (.loaded(.empty), 4902),
        ]
        for (index, testCase) in cases.enumerated() {
            admissionLookups.value = 0
            storage.withLock { $0 = testCase.0 }
            let template = try makeFixture(id: 60_105 + index, name: "switchEthereumChain")
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
            raw["body"] = ["address": account.normalizedAddress, "chainId": "0xa", "object": ["chainId": "0xa"]]
            let switching = try authorityFixture(raw)
            let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            XCTAssertEqual(admissionLookups.value, 1)
            let disposition = await admission.materialize(handle: enqueued.handle)
            XCTAssertFalse(enqueued.approvalRequired)
            XCTAssertEqual(disposition, .responseReady)
            let delivery = try await deliveredAuthority(enqueued.handle)
            if let expectedCode = testCase.1 {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, expectedCode)
                XCTAssertNil(delivery.response["result"])
                if expectedCode == ProviderResponseError.internalErrorCode {
                    XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
                }
            } else {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
            }
            let current = try await removalSnapshot()
            XCTAssertEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
        }
    }

    @MainActor
    func testUnavailableSameChainLookupKeepsAdmissionRetryableWithoutReservingCapacity() async throws {
        let switching = try sameChainFixture(id: 60_109, address: "")
        let available = LockedTestValue(false)
        let lookups = LockedTestValue(0)
        let testClock = try XCTUnwrap(clock)
        bridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: { chainId in
            lookups.increment()
            return available.value ? AuthorityTestNetworks.resolver.approvalResolution(chainId: chainId) : .unavailable
        })

        guard case .unavailable = await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) else {
            return XCTFail("Unavailable network storage must leave admission retryable")
        }
        XCTAssertEqual(lookups.value, 1)
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertTrue(profile.records.isEmpty)

        var pendingHandles = [RequestHandle]()
        for id in 60_190..<(60_190 + ExtensionBridge.maximumRequestsPerHost) {
            let fixture = try makeFixture(id: id)
            pendingHandles.append(try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle)
        }
        XCTAssertEqual(lookups.value, 1)
        for handle in pendingHandles {
            let rejected = await bridge.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
        }

        available.value = true
        let retried = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        XCTAssertEqual(retried.admissionKind, .new)
        XCTAssertFalse(retried.approvalRequired)
        XCTAssertEqual(lookups.value, 2)
        let delivery = try await deliveredAuthority(retried.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        let replay = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, retried.handle)
        XCTAssertFalse(replay.approvalRequired)
        XCTAssertEqual(lookups.value, 2)
    }

    @MainActor
    func testSlowSameChainLookupAllowsSameActorAndIndependentStoreOperations() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_000)
        _ = try await grantAuthority(account, id: 61_001, host: "unrelated.example")
        let original = try await removalSnapshot()
        let unrelated = try await removalSnapshot(host: "unrelated.example")
        let switching = try sameChainFixture(id: 61_002, address: account.normalizedAddress)
        let entered = expectation(description: "Same-chain lookup entered")
        let gate = SameChainLookupGate(entered: entered)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let independentBridge = makeBridge(clock: { testClock.date })
        let independentStore = removalStore()
        let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)

        let progressed = expectation(description: "Other bridge operations completed before lookup release")
        let completed = LockedTestValue(false)
        let progress = Task {
            guard case .snapshot(let sameActor) = await lookupBridge.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("The enqueue actor must remain available during lookup") }
            XCTAssertEqual(sameActor.version, original.version)
            guard case .revoked = await lookupBridge.revoke(
                configurationKey: "https://unrelated.example", provider: .ethereum,
                attempt: attempt(for: 61_003), expected: unrelated.version, profileIdentifier: nil
            ) else { return XCTFail("The enqueue actor must allow unrelated revocation") }
            guard case .snapshot = await independentBridge.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ), case .snapshot = independentStore.configurationSnapshot(
                configurationKey: switching.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Lookup must release the shared bridge lock") }
            completed.value = true
            progressed.fulfill()
        }
        await fulfillment(of: [progressed], timeout: 2)
        let completedBeforeRelease = completed.value
        gate.open()
        await progress.value
        let admission = try accepted(await pending.value)
        XCTAssertTrue(completedBeforeRelease)
        XCTAssertFalse(admission.approvalRequired)
        XCTAssertEqual(gate.calls, 1)
        let delivery = try await deliveredAuthority(admission.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
    }

    @MainActor
    func testConcurrentSlowSameChainLookupsDoNotReserveApprovalSlots() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_010)
        let original = try await removalSnapshot()
        for id in 61_011...61_013 { _ = try await admittedSigning(account, id: id) }
        let first = try sameChainFixture(id: 61_014, address: account.normalizedAddress)
        let second = try sameChainFixture(id: 61_015, address: account.normalizedAddress)
        let entered = expectation(description: "Both same-actor lookups entered")
        entered.expectedFulfillmentCount = 2
        let gate = SameChainLookupGate(entered: entered, expectedCalls: 2)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let firstPending = Task { await lookupBridge.enqueue(ingress: first.ingress, profileIdentifier: nil) }
        let secondPending = Task { await lookupBridge.enqueue(ingress: second.ingress, profileIdentifier: nil) }
        await fulfillment(of: [entered], timeout: 2)
        let beforeRelease = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(beforeRelease.records.filter(\.state.isActive).count, 3)
        XCTAssertFalse(beforeRelease.records.contains { $0.id == first.request.id || $0.id == second.request.id })
        gate.open()
        let admissions = try await [accepted(firstPending.value), accepted(secondPending.value)]
        for admission in admissions {
            XCTAssertFalse(admission.approvalRequired)
            let delivery = try await deliveredAuthority(admission.handle)
            XCTAssertTrue(delivery.response["result"] is NSNull)
        }
        XCTAssertEqual(gate.calls, 2)
        let after = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertEqual(after.records.filter(\.state.isActive).count, 3)
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
    }

    @MainActor
    func testSlowSameChainLookupRechecksRevokedOrChangedAuthority() async throws {
        let account = authorityTestAccount()
        for (index, revoke) in [true, false].enumerated() {
            let base = 61_030 + index * 10
            _ = try await grantAuthority(account, id: base)
            let original = try await removalSnapshot()
            let switching = try sameChainFixture(id: base + 1, address: account.normalizedAddress)
            let changedChain = try sameChainFixture(id: base + 2, chainId: "0xa", address: account.normalizedAddress)
            let entered = expectation(description: "Authority recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let changed = expectation(description: "Authority changed while lookup is blocked")
            let change = Task {
                if revoke {
                    guard case .revoked = await otherBridge.revoke(
                        configurationKey: switching.request.configurationKey, provider: .ethereum,
                        attempt: attempt(for: base + 3), expected: original.version, profileIdentifier: nil
                    ) else { return XCTFail("Expected revocation during lookup") }
                } else {
                    let admission = try accepted(await otherBridge.enqueue(ingress: changedChain.ingress, profileIdentifier: nil))
                    let result = await otherBridge.completeImmediate(handle: admission.handle, resolution: .ethereumChain("0xa"))
                    XCTAssertEqual(result, .persisted)
                }
                changed.fulfill()
            }
            await fulfillment(of: [changed], timeout: 2)
            gate.open()
            try await change.value
            guard case .unauthorized(let current, false) = await pending.value else {
                return XCTFail("A stale same-chain result must not commit after authority changes")
            }
            XCTAssertNotEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, revoke ? original.ethereumChainId : "0xa")
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertFalse(profile.records.contains { $0.id == switching.request.id })
        }
    }

    @MainActor
    func testSlowSameChainLookupRechecksDeadlineAndCancellation() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_050)
        for (index, cancel) in [false, true].enumerated() {
            let switching = try sameChainFixture(id: 61_051 + index, address: account.normalizedAddress)
            let entered = expectation(description: "Abandoned admission lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            if cancel { pending.cancel() }
            else { testClock.setDate(switching.request.admissionDeadline.addingTimeInterval(1)) }
            gate.open()
            let result = await pending.value
            switch (cancel, result) {
            case (false, .expired), (true, .unavailable): break
            default: XCTFail("Expired and canceled lookups must not admit a request")
            }
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertFalse(profile.records.contains { $0.id == switching.request.id })
        }
    }

    @MainActor
    func testSameChainAdmissionExpiresWhenFinalProfileReadCrossesDeadline() async throws {
        let request = try sameChainFixture(id: 61_053, address: "")
        let deadline = request.request.admissionDeadline
        let testClock = try XCTUnwrap(clock)
        testClock.setDate(deadline.addingTimeInterval(-1))
        let lookupFinished = LockedTestValue(false)
        let finalReads = LockedTestValue(0)
        let target = defaultProfileURL
        let originalProfile = try Data(contentsOf: target)
        let testBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: { chainID in
            defer { lookupFinished.value = true }
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainID)
        }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if lookupFinished.value, url == target {
                    finalReads.increment()
                    testClock.setDate(deadline.addingTimeInterval(1))
                }
                return data
            }
        })

        let result = await testBridge.enqueue(ingress: request.ingress, profileIdentifier: nil)
        XCTAssertGreaterThan(finalReads.value, 0)
        XCTAssertGreaterThan(testClock.date, deadline)
        guard case .expired = result else {
            return XCTFail("A same-chain switch expiring during its final profile read must not be admitted")
        }
        XCTAssertEqual(try Data(contentsOf: target), originalProfile)
    }

    @MainActor
    func testSlowSameChainLookupRechecksOriginAndProfileCapacity() async throws {
        let account = authorityTestAccount()
        for (index, fillsProfile) in [false, true].enumerated() {
            let base = 61_060 + index * 20
            let host = fillsProfile ? "profile-capacity.example" : "origin-capacity.example"
            _ = try await grantAuthority(account, id: base, host: host)
            var activeHandles = [RequestHandle]()
            let initialCount = fillsProfile ? ExtensionBridge.maximumRequests - 1 : ExtensionBridge.maximumRequestsPerHost - 1
            for offset in 0..<initialCount {
                let pendingHost = fillsProfile ? "capacity-\(offset / ExtensionBridge.maximumRequestsPerHost).example" : host
                let fixture = try makeFixture(id: base + 1 + offset, host: pendingHost)
                activeHandles.append(try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle)
            }
            let switching = try sameChainFixture(id: base + 10, address: account.normalizedAddress, host: host)
            let finalSlot = try makeFixture(id: base + 11, host: fillsProfile ? "last-slot.example" : host)
            let entered = expectation(description: "Capacity recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let filled = expectation(description: "Final active slot filled while lookup is blocked")
            let fill = Task {
                let result = await otherBridge.enqueue(ingress: finalSlot.ingress, profileIdentifier: nil)
                filled.fulfill()
                return result
            }
            await fulfillment(of: [filled], timeout: 2)
            gate.open()
            activeHandles.append(try accepted(await fill.value).handle)
            guard case .rejected = await pending.value else {
                return XCTFail("Admission must recheck capacity after lookup")
            }
            XCTAssertEqual(gate.calls, 1)
            for handle in activeHandles {
                let rejected = await bridge.reject(handle: handle)
                XCTAssertEqual(rejected, .persisted)
            }
        }
    }

    @MainActor
    func testSlowSameChainLookupRechecksReplayAndDuplicateIdentity() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 61_100)
        for (index, mismatches) in [false, true].enumerated() {
            let switching = try sameChainFixture(id: 61_101 + index * 2, address: account.normalizedAddress)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: switching.ingress.canonicalData) as? [String: Any])
            if mismatches { raw["id"] = switching.request.id + 1 }
            let duplicate = try authorityFixture(raw)
            let entered = expectation(description: "Replay recheck lookup entered")
            let gate = SameChainLookupGate(entered: entered)
            defer { gate.open() }
            let testClock = try XCTUnwrap(clock)
            let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
            let otherBridge = makeBridge(clock: { testClock.date })
            let pending = Task { await lookupBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil) }
            await fulfillment(of: [entered], timeout: 2)
            let admitted = expectation(description: "Duplicate admitted while first lookup is blocked")
            let duplicateTask = Task {
                let result = await otherBridge.enqueue(ingress: duplicate.ingress, profileIdentifier: nil)
                admitted.fulfill()
                return result
            }
            await fulfillment(of: [admitted], timeout: 2)
            gate.open()
            let duplicateAdmission = try accepted(await duplicateTask.value)
            let result = await pending.value
            if mismatches {
                guard case .rejected = result else { return XCTFail("A conflicting attempt must not reuse the prepared result") }
            } else {
                let replay = try accepted(result)
                XCTAssertEqual(replay.handle, duplicateAdmission.handle)
                XCTAssertEqual(replay.nativeDeliveryNonce, duplicateAdmission.nativeDeliveryNonce)
                XCTAssertEqual(replay.admissionKind, .replay)
                XCTAssertFalse(replay.approvalRequired)
            }
            XCTAssertEqual(gate.calls, 1)
            let profile = try PropertyListDecoder().decode(
                ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
            )
            XCTAssertEqual(profile.records.filter { $0.enqueueAttempt == switching.request.enqueueAttempt }.count, 1)
        }
    }

    @MainActor
    func testSlowSameChainLookupLimitKeepsCanceledReadsCountedUntilTheyFinish() async throws {
        let requests = try (0..<ExtensionBridge.maximumRequests).map { index in
            try sameChainFixture(id: 61_120 + index, address: "", host: "lookup-\(index).example")
        }
        let overflow = try sameChainFixture(id: 61_140, address: "", host: "lookup-overflow.example")
        let entered = expectation(description: "Every permitted lookup entered")
        entered.expectedFulfillmentCount = ExtensionBridge.maximumRequests
        let gate = SameChainLookupGate(entered: entered, expectedCalls: ExtensionBridge.maximumRequests)
        defer { gate.open() }
        let testClock = try XCTUnwrap(clock)
        let lookupBridge = makeBridge(clock: { testClock.date }, ethereumNetworkResolver: gate.resolve)
        let pending = requests.map { request in
            Task { await lookupBridge.enqueue(ingress: request.ingress, profileIdentifier: nil) }
        }
        await fulfillment(of: [entered], timeout: 5)
        pending[0].cancel()
        let overflowFinished = expectation(description: "Overflow rejected before blocked lookups finish")
        let overflowTask = Task {
            let result = await lookupBridge.enqueue(ingress: overflow.ingress, profileIdentifier: nil)
            overflowFinished.fulfill()
            return result
        }
        await fulfillment(of: [overflowFinished], timeout: 2)
        let beforeRelease = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertTrue(beforeRelease.records.isEmpty)
        gate.open()
        guard case .unavailable = await overflowTask.value else {
            return XCTFail("A canceled but unfinished lookup must retain its in-flight slot")
        }
        for (index, task) in pending.enumerated() {
            let result = await task.value
            if index == 0 {
                guard case .unavailable = result else { return XCTFail("Canceled lookup must not admit a request") }
            } else {
                XCTAssertFalse(try accepted(result).approvalRequired)
            }
        }
        XCTAssertEqual(gate.calls, ExtensionBridge.maximumRequests)
        let retry = try accepted(await lookupBridge.enqueue(ingress: overflow.ingress, profileIdentifier: nil))
        XCTAssertFalse(retry.approvalRequired)
        XCTAssertEqual(gate.calls, ExtensionBridge.maximumRequests + 1)
        let after = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertFalse(after.records.contains { $0.id == requests[0].request.id })
    }

    @MainActor
    func testSlowImmediateCompletionRechecksRevokedOrChangedAuthority() async throws {
        for (index, revoke) in [true, false].enumerated() {
            let base = 61_200 + index * 10
            let host = "completion-authority-\(index).example"
            let switching = try sameChainFixture(id: base, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Immediate completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
            let original = try await removalSnapshot(host: host)
            let replacement = try sameChainFixture(id: base + 1, chainId: "0xa4b1", address: "", host: host)
            let replacementHandle: RequestHandle?
            if revoke {
                replacementHandle = nil
            } else {
                replacementHandle = try accepted(await bridge.enqueue(ingress: replacement.ingress, profileIdentifier: nil)).handle
            }
            let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
            await fulfillment(of: [entered], timeout: 2)
            let changed = expectation(description: "Authority changed during immediate resolution")
            let change = Task {
                guard case .snapshot = await completionBridge.configurationSnapshot(
                    configurationKey: switching.request.configurationKey, profileIdentifier: nil
                ) else { return XCTFail("The completion actor must remain responsive") }
                if revoke {
                    guard case .revoked = await completionBridge.revoke(
                        configurationKey: switching.request.configurationKey, provider: .ethereum,
                        attempt: attempt(for: base + 2), expected: original.version, profileIdentifier: nil
                    ) else { return XCTFail("Expected revocation during immediate resolution") }
                } else {
                    let result = await bridge.completeImmediate(handle: try XCTUnwrap(replacementHandle), resolution: .ethereumChain("0xa4b1"))
                    XCTAssertEqual(result, .persisted)
                }
                changed.fulfill()
            }
            await fulfillment(of: [changed], timeout: 2)
            gate.open()
            try await change.value
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let current = try await removalSnapshot(host: host)
            XCTAssertNotEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, revoke ? "0x1" : "0xa4b1")
            XCTAssertEqual(gate.calls, 1)
        }
    }

    @MainActor
    func testSlowImmediateCompletionRechecksDeadlineAndCancellationBeforeRetry() async throws {
        for (index, cancel) in [false, true].enumerated() {
            let host = "completion-expiry-\(index).example"
            let switching = try sameChainFixture(id: 61_230 + index, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Abandoned immediate completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
            let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
            await fulfillment(of: [entered], timeout: 2)
            if cancel { pending.cancel() }
            else { clock.setDate(switching.request.admissionDeadline.addingTimeInterval(1)) }
            gate.open()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let unchanged = try await removalSnapshot(host: host)
            XCTAssertEqual(unchanged.ethereumChainId, "0x1")
            if cancel {
                guard case .found(let snapshot) = await completionBridge.load(handle: handle) else {
                    return XCTFail("Canceled completion must preserve the pending request")
                }
                XCTAssertEqual(snapshot.phase, .queued)
                let retried = await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa"))
                XCTAssertEqual(retried, .persisted)
                let selected = try await removalSnapshot(host: host)
                XCTAssertEqual(selected.ethereumChainId, "0xa")
                XCTAssertEqual(gate.calls, 2)
            } else {
                let response = try responseJSON(await completionBridge.prepareResponseDelivery(
                    id: handle.id, configurationKey: switching.request.configurationKey,
                    requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
                ))
                XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
                XCTAssertNil(response["result"])
                XCTAssertEqual(gate.calls, 1)
            }
        }
    }

    func testPendingImmediateCompletionRechecksReadDeadlineWithoutDuplicatingLocalReads() async throws {
        for (index, mode) in [(network: false, native: false), (network: true, native: false), (network: true, native: true)].enumerated() {
            for expiresDuringRead in [false, true] {
                let id = 61_234 + index * 2 + (expiresDuringRead ? 1 : 0)
                let host = "completion-read-\(id).example"
                let fixture = try sameChainFixture(id: id, chainId: "0xa", address: "", host: host)
                let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
                let owner = storedRequestNativeOwner()
                if mode.native {
                    let receipt = await bridge.recordNativeDeliveryReceipt(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                    )
                    XCTAssertEqual(receipt, .persisted)
                }
                let expectedReads = mode.network ? 2 : 1
                let profileReads = LockedTestValue(0)
                let ledgerReads = LockedTestValue(0)
                let target = defaultProfileURL
                let ledger = rootURL.appendingPathComponent("wallet-authority-revocations.state")
                let deadline = fixture.request.admissionDeadline
                let testClock = try XCTUnwrap(clock)
                testClock.setDate(deadline.addingTimeInterval(-0.01))
                let writer = makeBridge(clock: { testClock.date }, configureIO: { io in
                    let readSnapshot = io.readSnapshot
                    io.readSnapshot = { url, maximumBytes in
                        let result = readSnapshot(url, maximumBytes)
                        if url == ledger { ledgerReads.increment() }
                        if url == target, profileReads.increment() == expectedReads, expiresDuringRead {
                            testClock.setDate(deadline)
                        }
                        return result
                    }
                })
                let resolution: ImmediateResolution = mode.network ? .ethereumChain("0xa") : .failure(.internalError)
                let result: ExtensionBridge.StoreMutationResult
                if mode.native {
                    result = await writer.completeNativeImmediate(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier, resolution: resolution
                    )
                } else {
                    result = await writer.completeImmediate(handle: admission.handle, resolution: resolution)
                }
                XCTAssertEqual(result, expiresDuringRead ? .ownershipLost : .persisted)
                XCTAssertEqual(profileReads.value, expectedReads)
                XCTAssertEqual(ledgerReads.value, expectedReads)
                let authority = try await removalSnapshot(host: host)
                XCTAssertEqual(authority.ethereumChainId, mode.network && !expiresDuringRead ? "0xa" : "0x1")
                let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                    id: admission.handle.id, configurationKey: fixture.request.configurationKey,
                    requestToken: admission.handle.requestToken, profileIdentifier: nil, access: .worker
                ))
                if expiresDuringRead || !mode.network {
                    XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int,
                        expiresDuringRead ? ProviderResponseError.userRejectedCode : ProviderResponseError.internalErrorCode)
                    XCTAssertNil(delivered["result"])
                } else {
                    XCTAssertTrue(delivered["result"] is NSNull)
                    XCTAssertNil(delivered["error"])
                }
            }
        }
    }

    func testLocalImmediateCompletionExpiresDuringResponseResolution() async throws {
        let fixture = try makeFixture(id: 61_246)
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let testClock = try XCTUnwrap(clock)
        let deadline = fixture.request.admissionDeadline
        testClock.setDate(deadline.addingTimeInterval(-0.01))
        let writer = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { testClock.date }, fileIO: approvalStoreIO(directoryBoundary: rootURL),
                resolveImmediate: { resolution, request in
                    testClock.setDate(deadline)
                    return resolution.response(for: request)
                }
            )
        ))

        let result = await writer.completeImmediate(handle: admission.handle, resolution: .failure(.internalError))
        XCTAssertEqual(result, .ownershipLost)
        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            id: admission.handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: admission.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
        XCTAssertNil(delivered["result"])
    }

    @MainActor
    func testSlowImmediateCompletionCannotOverwriteANewClaim() async throws {
        let host = "completion-claim.example"
        let switching = try sameChainFixture(id: 61_240, chainId: "0xa", address: "", host: host)
        let entered = expectation(description: "Unclaimed completion resolver entered")
        let gate = ImmediateCompletionGate(entered: entered)
        defer { gate.open() }
        let completionBridge = makeCompletionBridge(gate: gate)
        let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
        let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
        await fulfillment(of: [entered], timeout: 2)
        let claimed = expectation(description: "Request claimed during immediate resolution")
        let claiming = Task {
            let result = await completionBridge.claim(handle: handle)
            claimed.fulfill()
            return result
        }
        await fulfillment(of: [claimed], timeout: 2)
        gate.open()
        let claim = try approvalClaim(await claiming.value)
        defer { claim.releaseUnapproved() }
        let result = await pending.value
        XCTAssertEqual(result, .ownershipLost)
        guard case .found(let snapshot) = await completionBridge.load(handle: handle) else {
            return XCTFail("Expected the claimed request to remain")
        }
        XCTAssertEqual(snapshot.phase, .approving)
        let unchanged = try await removalSnapshot(host: host)
        XCTAssertEqual(unchanged.ethereumChainId, "0x1")
        XCTAssertTrue(claim.adoptForExecution())
        let rejected = await completionBridge.complete(claim: claim, resolution: .failure(.userRejected))
        XCTAssertEqual(rejected, .persisted)
        XCTAssertEqual(gate.calls, 1)
    }

    @MainActor
    func testSlowImmediateCompletionRechecksNativeReceiptOwnership() async throws {
        for (index, nativeAtStart) in [false, true].enumerated() {
            let host = "completion-receipt-\(index).example"
            let switching = try sameChainFixture(id: 61_250 + index, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Receipt-bound completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let admission = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            let firstOwner = storedRequestNativeOwner()
            let nextOwner = storedRequestNativeOwner()
            if nativeAtStart {
                let recorded = await completionBridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: firstOwner
                )
                XCTAssertEqual(recorded, .persisted)
            }
            let pending = Task {
                if nativeAtStart {
                    return await completionBridge.completeNativeImmediate(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: firstOwner.runtimeInstanceIdentifier, resolution: .ethereumChain("0xa")
                    )
                }
                return await completionBridge.completeImmediate(handle: admission.handle, resolution: .ethereumChain("0xa"))
            }
            await fulfillment(of: [entered], timeout: 2)
            let adopted = expectation(description: "Native receipt changed during immediate resolution")
            let adoption = Task {
                if nativeAtStart {
                    let cleared = await completionBridge.clearNativeDeliveryReceipt(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: firstOwner.runtimeInstanceIdentifier
                    )
                    XCTAssertEqual(cleared, .persisted)
                }
                let recorded = await completionBridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: nextOwner
                )
                XCTAssertEqual(recorded, .persisted)
                adopted.fulfill()
            }
            await fulfillment(of: [adopted], timeout: 2)
            gate.open()
            await adoption.value
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let unchanged = try await removalSnapshot(host: host)
            XCTAssertEqual(unchanged.ethereumChainId, "0x1")
            guard case .found(let snapshot) = await completionBridge.load(handle: admission.handle) else {
                return XCTFail("Expected the new native receipt to remain")
            }
            XCTAssertEqual(snapshot.nativeDeliveryReceipt?.owner, nextOwner)
            let retried = await completionBridge.completeNativeImmediate(
                handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                runtimeInstanceIdentifier: nextOwner.runtimeInstanceIdentifier, resolution: .ethereumChain("0xa")
            )
            XCTAssertEqual(retried, .persisted)
            let selected = try await removalSnapshot(host: host)
            XCTAssertEqual(selected.ethereumChainId, "0xa")
            XCTAssertEqual(gate.calls, 2)
        }
    }

    @MainActor
    func testSwitchCannotTreatDappChainAsNativeSameChainContext() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_110)
        let original = try await removalSnapshot()
        let template = try makeFixture(id: 60_111, name: "switchEthereumChain")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        raw["body"] = ["address": account.normalizedAddress, "chainId": "0xa", "object": ["chainId": "0xa"]]
        let switching = try authorityFixture(raw)
        XCTAssertNil(switching.request.authorizedEthereumChainId)
        let enqueued = try accepted(await bridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        let record = try XCTUnwrap(profile.records.first { $0.handle == enqueued.handle })
        XCTAssertNil(record.state.request?.request(for: record).authorizedEthereumChainId)
        let hydrated = try XCTUnwrap(ExtensionRequestProfile(state: profile).request(for: record))
        XCTAssertEqual(hydrated.authorizedEthereumChainId, "0x1")
        var catalogReads = 0
        let admission = DappRequestAdmission(store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: {
            catalogReads += 1
            return nil
        })
        let disposition = await admission.materialize(handle: enqueued.handle)
        XCTAssertEqual(disposition, .approvalRequired)
        XCTAssertEqual(catalogReads, 1)
        let emptyCatalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [])
        let deniedAdmission = DappRequestAdmission(
            store: bridge, requestProcessor: requestProcessorForTesting(), reviewCatalog: { emptyCatalog }
        )
        let denied = await deniedAdmission.materialize(handle: enqueued.handle)
        XCTAssertEqual(denied, .responseReady)
        let delivery = try await deliveredAuthority(enqueued.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertNil(delivery.response["result"])
        let current = try await removalSnapshot()
        XCTAssertEqual(current.version, original.version)
        XCTAssertEqual(current.ethereumChainId, original.ethereumChainId)
    }

    func testUnpinnedConnectionsSurviveUnrelatedPermissionChanges() async throws {
        let ethereum = try makeFixture(id: 60_115, name: "requestAccounts", host: "new.example")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: ethereum.ingress.canonicalData) as? [String: Any])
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
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        raw["authority"] = other.version.json
        let wrongOrigin = try authorityFixture(raw)
        guard case .unauthorized = await bridge.enqueue(ingress: wrongOrigin.ingress, profileIdentifier: nil),
              case .unauthorized = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: UUID()) else {
            return XCTFail("Permission-free requests must retain origin and profile binding")
        }
    }

    func testNativeClaimExecutesWithoutWorkerAndExpiresOnNativeDeadline() async throws {
        let fixture = try makeFixture(id: 60_030, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let claim = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date)
        guard case .claimed(let nativeClaim) = claim else { return XCTFail("Native approval must execute directly") }
        XCTAssertEqual(nativeClaim.executionDeadline, clock.date.addingTimeInterval(150))
        let competing = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date)
        XCTAssertEqual(competing, .executing)
        XCTAssertTrue(nativeClaim.adoptForExecution())
        clock.setDate(nativeClaim.executionDeadline)
        let expiredCompletion = await bridge.complete(claim: nativeClaim, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(expiredCompletion, .ownershipLost)
        nativeClaim.releaseUnapproved()
    }

    func testNativeClaimCannotReviveApprovalAfterAuthorityRevocation() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_032)
        let signing = try await admittedSigning(account, id: 60_033)
        _ = try await recordNativeDelivery(handle: signing.handle)
        let approvedAt = clock.date
        guard case .found(let delivered) = await bridge.load(handle: signing.handle),
              let receipt = delivered.nativeDeliveryReceipt,
              case .snapshot(let current) = await bridge.configurationSnapshot(
                configurationKey: signing.request.configurationKey, profileIdentifier: nil
              ), case .revoked = await bridge.revoke(
                configurationKey: signing.request.configurationKey, provider: .ethereum,
                attempt: attempt(for: 60_034), expected: current.version, profileIdentifier: nil
              ) else { return XCTFail("Expected revocation after delivery") }
        let consent = try await Self.reviewedConsent(delivered, approvedAt: approvedAt, nativeReceipt: receipt)
        let result = await bridge.claimNativeExecution(consent: consent)
        XCTAssertEqual(result, .responded)
        let response = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((response.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testPreviousPermitCannotCommitANewerNativeClaim() async throws {
        let fixture = try makeTransactionFixture(id: 60_035)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let originalClaim = try approvalClaim(await bridge.claim(handle: handle))
        let originalPermit = try await reviewedExecution(originalClaim)
        let rollback = await bridge.abandon(permit: originalPermit.permit)
        XCTAssertEqual(rollback, .persisted)

        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let currentClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        let currentPermit = try await reviewedExecution(currentClaim)
        defer { currentPermit.releaseLease() }
        let staleCheckpoint = await prepareReviewedBroadcast(originalPermit, in: bridge)
        let staleCompletion = await completeReviewedExecution(originalPermit, in: bridge)
        XCTAssertEqual(staleCheckpoint, .ownershipLost)
        XCTAssertEqual(staleCompletion, .ownershipLost)
        guard case .found(let current) = await bridge.load(handle: handle) else {
            return XCTFail("Expected current claim to survive stale commits")
        }
        XCTAssertEqual(current.nativeExecutionContext, try nativeApproval(currentClaim).context)
        XCTAssertTrue(current.hasActiveExecution)
        let checkpoint = await prepareReviewedBroadcast(currentPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let completion = await completeReviewedExecution(currentPermit, in: bridge)
        XCTAssertEqual(completion, .persisted)
    }

    func testConcurrentNativeClaimersPersistOnlyOneAtomicTransition() async throws {
        let fixture = try makeFixture(id: 60_031, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let owner = storedRequestNativeOwner()
        let delivered = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
        )
        XCTAssertEqual(delivered, .persisted)
        let now = clock.date
        let writes = LockedTestValue(0)
        let baseIO = ExtensionRequestStoreFiles.IO.live(directoryBoundary: rootURL)
        let atomicWrite: @Sendable (Data, URL) throws -> Void = { data, url in
            writes.withValue { $0 += 1 }
            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
            ) as? [String: Any])
            let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
            let state = try XCTUnwrap(records.first?["state"] as? [String: Any])
            XCTAssertEqual(Set(state.keys), ["claimed"])
            try baseIO.replace(data, url)
        }
        let first = makeBridge(clock: { now },
            configureIO: { io in
                io.replace = atomicWrite
            })
        let second = makeBridge(clock: { now },
            configureIO: { io in
                io.replace = atomicWrite
            })
        let consent = try await nativeConsent(handle: admission.handle, approvedAt: now)
        async let firstResult = first.claimNativeExecution(consent: consent)
        async let secondResult = second.claimNativeExecution(consent: consent)
        let results = await [firstResult, secondResult]
        let claims = results.compactMap { result -> ExtensionBridge.ApprovalClaim? in
            guard case .claimed(let claim) = result else { return nil }
            return claim
        }
        defer { claims.forEach { $0.releaseUnapproved() } }
        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(results.filter { $0 == .executing }.count, 1)
        XCTAssertEqual(writes.value, 1)
        guard case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected persisted execution")
        }
        XCTAssertTrue(snapshot.hasActiveExecution)
        XCTAssertFalse(snapshot.isQueuedForNativeApproval)
        XCTAssertEqual(snapshot.nativeApproval?.approvedAt, now)
        XCTAssertEqual(snapshot.nativeExecutionContext, try claims.first.map { try nativeApproval($0).context })
    }

    @MainActor
    func testReturnToReviewRequiresFreshConsentAndPreservesRequestIdentity() async throws {
        for native in [false, true] {
            let fixture = try makeTransactionFixture(id: native ? 60_052 : 60_051)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let original) = await bridge.load(handle: handle) else {
                return XCTFail("Expected original review")
            }
            let consent = try Self.reviewedConsent(original, approvedAt: clock.date)
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    return XCTFail("Expected native claim")
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(claim.adoptForExecution())
            let oldApproval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision
            )).get()
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .persisted)
            XCTAssertFalse(consent.authorizationIsAvailable)
            XCTAssertFalse(claim.adoptForExecution())
            XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
            guard case .found(let pending) = await bridge.load(handle: handle),
                  case .queued = pending.state else { return XCTFail("Expected a fresh pending review") }
            XCTAssertEqual(pending.requestBinding, original.requestBinding)
            XCTAssertEqual(pending.nativeDeliveryReceipt, original.nativeDeliveryReceipt)
            XCTAssertEqual(pending.nativeDeliveryNonce, original.nativeDeliveryNonce)
            XCTAssertEqual(pending.createdAt, original.createdAt)
            XCTAssertEqual(pending.request?.admissionDeadline, original.request?.admissionDeadline)
            XCTAssertNil(pending.nativeApproval)
            XCTAssertNil(pending.nativeExecutionContext)
            let stored = try Data(contentsOf: defaultProfileURL)
            if native {
                let writer = try XCTUnwrap(bridge)
                async let first = writer.claimNativeExecution(consent: consent)
                async let second = writer.claimNativeExecution(consent: consent)
                let repeated = await [first, second]
                XCTAssertEqual(repeated, [.reviewRequired, .reviewRequired])
                XCTAssertEqual(try Data(contentsOf: defaultProfileURL), stored)
            }
            let freshConsent = try Self.reviewedConsent(pending, approvedAt: consent.approvedAt)
            XCTAssertFalse(freshConsent.sharesAuthorization(with: consent))
            let freshClaim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: freshConsent) else {
                    return XCTFail("Expected a fresh native claim")
                }
                freshClaim = value
            } else {
                freshClaim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(freshClaim.adoptForExecution())
            let staleAuthorization = await bridge.authorize(claim: freshClaim, approval: oldApproval)
            XCTAssertEqual(staleAuthorization, .ownershipLost)
            XCTAssertTrue(freshConsent.authorizationIsAvailable)
            let freshApproval = try freshConsent.resolve(context: approvalResolutionContextForTesting(
                action: freshConsent.intent.action, decision: freshConsent.decision
            )).get()
            guard case .authorized(let permit) = await bridge.authorize(claim: freshClaim, approval: freshApproval) else {
                return XCTFail("The fresh consent must still authorize")
            }
            let abandoned = await bridge.abandon(permit: permit)
            XCTAssertEqual(abandoned, .persisted)
            if !native { _ = await bridge.reject(handle: handle) }
        }
    }

    @MainActor
    func testNativeReviewRetryFencesConcurrentOldClaimsAndReplacementConsent() async throws {
        let fixture = try makeTransactionFixture(id: 60_053)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            return XCTFail("Expected native request")
        }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        let replacement = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
            return XCTFail("Expected native claim")
        }
        XCTAssertTrue(claim.adoptForExecution())
        let originalData = try Data(contentsOf: defaultProfileURL)
        let mismatchedReturn = await bridge.returnToReview(claim: claim, consent: replacement)
        XCTAssertEqual(mismatchedReturn, .ownershipLost)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalData)
        XCTAssertTrue(consent.authorizationIsAvailable)
        let replacementApproval = try replacement.resolve(context: approvalResolutionContextForTesting(
            action: replacement.intent.action, decision: replacement.decision
        )).get()
        let mismatchedAuthorization = await bridge.authorize(claim: claim, approval: replacementApproval)
        XCTAssertEqual(mismatchedAuthorization, .ownershipLost)
        XCTAssertTrue(replacement.authorizationIsAvailable)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let writer = try XCTUnwrap(bridge)
        async let returning = writer.returnToReview(claim: claim, consent: consent)
        async let first = observer.claimNativeExecution(consent: consent)
        async let second = observer.claimNativeExecution(consent: consent)
        let returned = await returning
        let attempts = await [first, second]
        XCTAssertEqual(returned, .persisted)
        XCTAssertTrue(attempts.allSatisfy { $0 == .executing || $0 == .reviewRequired })
        let replay = await observer.claimNativeExecution(consent: consent)
        XCTAssertEqual(replay, .reviewRequired)
        guard case .found(let pending) = await bridge.load(handle: handle),
              case .queued(_, .delivered) = pending.state else {
            return XCTFail("Old attempts must leave the new review pending")
        }
        XCTAssertEqual(pending.nativeDeliveryReceipt, snapshot.nativeDeliveryReceipt)
    }

    @MainActor
    func testReturnToReviewCannotUndoAuthorizationExecutionBroadcastOrCompletion() async throws {
        for (index, stage) in ["unadopted", "authorized", "executing", "broadcast", "completed"].enumerated() {
            let fixture = try makeTransactionFixture(id: 60_060 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected claim")
            }
            var retainedPermit: ExtensionBridge.ApprovedExecutionPermit?
            if stage != "unadopted" {
                XCTAssertTrue(claim.adoptForExecution())
                let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                    action: consent.intent.action, decision: consent.decision
                )).get()
                let authorization = await bridge.authorize(claim: claim, approval: approval)
                guard case .authorized(let permit) = authorization else {
                    return XCTFail("Expected permit for \(stage), received \(authorization)")
                }
                retainedPermit = permit
                if stage != "authorized" { XCTAssertTrue(permit.consumeExecution()) }
                if stage == "broadcast" {
                    let broadcast = try await preparedBroadcastForTesting(permit: permit, clock: { [clock = clock!] in clock.date })
                    guard case .prepared = await bridge.prepareBroadcast(permit: permit, broadcast: broadcast) else {
                        return XCTFail("Expected broadcast checkpoint")
                    }
                } else if stage == "completed" {
                    let completion = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
                    let completed = await bridge.complete(permit: permit, result: completion)
                    XCTAssertEqual(completed, .persisted)
                }
            }
            let before = try Data(contentsOf: defaultProfileURL)
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .ownershipLost, stage)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before, stage)
            retainedPermit?.releaseLease()
            claim.releaseUnapproved()
            await bridge.performMaintenance(profileIdentifier: nil)
            if stage == "authorized" {
                let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
                let entries = try nonceReservations(in: Data(contentsOf: journal))
                if entries.contains(where: { $0["requestID"] as? Int == handle.id &&
                    ["reserved", "broadcasting"].contains($0["phase"] as? String ?? "") }) {
                    let alias = rootURL.appendingPathComponent("ethereum-owner-" + operationLockURL(handle).lastPathComponent)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path),
                                  "Maintenance removed the alternate lock name for an active nonce owner")
                }
            }
        }
    }

    @MainActor
    func testReturnToReviewCannotExtendDeadlineOrUndoRevocation() async throws {
        for revoked in [false, true] {
            let fixture = try makeTransactionFixture(id: revoked ? 60_071 : 60_070)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected claim")
            }
            XCTAssertTrue(claim.adoptForExecution())
            if revoked {
                try removalStore().withRevokedWalletAuthority(matching: .wallet(id: authorityTestAccount().walletID)) {}
            } else {
                clock.setDate(claim.executionDeadline)
            }
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .ownershipLost)
            claim.releaseUnapproved()
            guard case .found(let terminal) = await bridge.load(handle: handle) else { return XCTFail("Expected retained response") }
            XCTAssertEqual(terminal.phase, .responded)
            XCTAssertNil(terminal.nativeDeliveryReceipt)
        }
    }

    @MainActor
    func testReturnToReviewConfirmsDurablePublicationBeforeReleasingLease() async throws {
        for (index, mode) in ["beforeWrite", "afterWrite", "failedSync"].enumerated() {
            let fixture = try makeTransactionFixture(id: 60_080 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected native claim")
            }
            XCTAssertTrue(claim.adoptForExecution())
            let lockURL = operationLockURL(handle)
            let synchronizations = LockedTestValue(0)
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                    XCTAssertFalse(consent.authorizationIsAvailable)
                    let contender = AuthorityFileLock(fileURL: lockURL)
                    XCTAssertFalse(try contender.tryAcquireExisting())
                    if mode != "beforeWrite" { try baseIO.replace(data, url) }
                    throw Failure.injectedWrite
                }
                    io.synchronizePublishedFile = { url in
                    synchronizations.withValue { $0 += 1 }
                    let contender = AuthorityFileLock(fileURL: lockURL)
                    XCTAssertFalse(try contender.tryAcquireExisting())
                    if mode == "failedSync" { throw Failure.injectedWrite }
                    try baseIO.synchronizePublishedFile(url)
                }
                }
            )
            let returned = await writer.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, mode == "afterWrite" ? .persisted : .retryablePersistenceFailure, mode)
            XCTAssertEqual(synchronizations.value, mode == "beforeWrite" ? 0 : 1, mode)
            XCTAssertFalse(consent.authorizationIsAvailable)
            if mode == "afterWrite" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
                guard case .found(let pending) = await bridge.load(handle: handle),
                      case .queued(_, .delivered) = pending.state else {
                    return XCTFail("Durable read-back must preserve a fresh review")
                }
            } else {
                let contender = AuthorityFileLock(fileURL: lockURL)
                XCTAssertFalse(try contender.tryAcquireExisting())
                claim.releaseUnapproved()
                let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
                _ = await bridge.interruptNativeApproval(
                    handle: handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
                )
            }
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
            XCTAssertEqual(retained.version, revoked.version)
            XCTAssertEqual(retained.version.context, before.context)
            let profile = try storedProfile()
            XCTAssertNotNil((profile["origins"] as? [String: Any])?[origin])
            XCTAssertEqual((profile["mutationReceipts"] as? [Any])?.count, 0)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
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

    func testFullProfileRefusesNewOriginsWithoutEvictingConnectionsOrBlockingExistingSites() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_010)
        var profile = try storedProfile()
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        let connected = try XCTUnwrap(origins["https://wallet.example"])
        for index in 0..<(ExtensionRequestProfile.maximumOrigins - origins.count) {
            origins["https://connected-\(index).example"] = connected
        }
        profile["origins"] = origins
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: defaultProfileURL, options: .atomic)
        let original = try Data(contentsOf: defaultProfileURL)
        for (index, provider) in [InpageProvider.ethereum, .solana].enumerated() {
            let incoming = try makeConnectionFixture(id: 62_011 + index, provider: provider, host: "new.example")
            guard case .originCapacityReached = await bridge.enqueue(ingress: incoming.ingress, profileIdentifier: nil) else {
                return XCTFail("Profile capacity must be a definite refusal")
            }
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        let existing = try makeConnectionFixture(id: 62_013, provider: .ethereum, host: "connected-0.example")
        _ = try accepted(await bridge.enqueue(ingress: existing.ingress, profileIdentifier: nil))
    }

    func testOriginCapacityEvictsUnusedChainPreferencesWithoutRevokingProtectedOrigins() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_000)
        clock.setDate(clock.date.addingTimeInterval(3_601))
        await bridge.performMaintenance(profileIdentifier: nil)
        let pending = try makeFixture(id: 62_001, name: "requestAccounts", host: "pending.example")
        let pendingHandle = try accepted(await bridge.enqueue(ingress: pending.ingress, profileIdentifier: nil)).handle
        guard case .snapshot(let receiptAuthority) = await bridge.configurationSnapshot(
            configurationKey: "https://receipt.example", profileIdentifier: nil
        ), case .revoked = await bridge.revoke(
            configurationKey: "https://receipt.example", provider: .ethereum,
            attempt: attempt(for: 62_002), expected: receiptAuthority.version, profileIdentifier: nil
        ) else { return XCTFail("Expected retained revocation receipt") }

        var profile = try storedProfile()
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        let sequence = try XCTUnwrap(profile["authoritySequence"] as? Int)
        let unused: [String: Any] = [
            "ethereumChainId": "0xa", "revisions": ["ethereum": sequence, "solana": sequence],
        ]
        for index in 0..<(512 - origins.count) { origins["https://z\(index).example"] = unused }
        profile["origins"] = origins
        try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            .write(to: defaultProfileURL, options: .atomic)
        let evictedVersion = try authorityVersion("https://z0.example")
        let incoming = try makeFixture(id: 62_003, name: "requestAccounts", host: "new.example")
        let admitted = try accepted(await bridge.enqueue(ingress: incoming.ingress, profileIdentifier: nil))
        XCTAssertEqual(admitted.revisions, incoming.ingress.authority.revisions)
        let claim = try approvalClaim(await bridge.claim(handle: admitted.handle))
        let released = await bridge.abandon(claim: claim)
        XCTAssertEqual(released, .persisted)

        let retained = try XCTUnwrap(try storedProfile()["origins"] as? [String: Any])
        XCTAssertEqual(retained.count, 512)
        XCTAssertNil(retained["https://z0.example"])
        XCTAssertNotNil(retained["https://pending.example"])
        XCTAssertNotNil(retained["https://receipt.example"])
        guard case .snapshot(let connected) = await bridge.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ), case .found = await bridge.load(handle: pendingHandle),
           case .stale(let evicted) = await bridge.revoke(
            configurationKey: "https://z0.example", provider: .ethereum,
            attempt: attempt(for: 62_004), expected: evictedVersion, profileIdentifier: nil
        ) else { return XCTFail("Protected origins must survive and evicted authority must be stale") }
        XCTAssertEqual(connected.ethereumAccount, account)
        XCTAssertEqual(evicted.ethereumChainId, "0x1")
        XCTAssertEqual(evicted.version.context, evictedVersion.context)
        XCTAssertGreaterThan(evicted.version.revisions.ethereum, evictedVersion.revisions.ethereum)
    }

    func testAdmissionRejectsPayloadThatExceedsLimitAfterAuthorityBinding() async throws {
        let pinned = try makeFixture(id: 60_060)
        let pinnedHandle = try accepted(await bridge.enqueue(ingress: pinned.ingress, profileIdentifier: nil)).handle
        guard case .snapshot(var current) = await bridge.configurationSnapshot(
            configurationKey: pinned.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected authority") }
        for id in 60_061...60_069 {
            guard case .revoked(let next) = await bridge.revoke(
                configurationKey: pinned.request.configurationKey, provider: .solana,
                attempt: attempt(for: id), expected: current.version, profileIdentifier: nil
            ) else { return XCTFail("Expected Solana revision to advance") }
            current = next
        }
        XCTAssertEqual(current.version.revisions.solana, 9)
        let template = try makeFixture(id: 60_070)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        raw["name"] = "requestAccounts"
        raw["body"] = ["address": "", "object": ["padding": ""]]
        raw["authority"] = ["context": current.version.context, "revisions": current.version.revisions.json] as [String: Any]
        let emptySize = try XCTUnwrap(ExtensionBridge.payloadData(raw, options: [.sortedKeys])).count
        let paddingCount = ExtensionBridge.maximumPayloadBytes - emptySize
        raw["body"] = ["address": "", "object": ["padding": String(repeating: "x", count: paddingCount)]]
        let oversizedAfterBinding = try authorityFixture(raw)
        XCTAssertEqual(oversizedAfterBinding.ingress.canonicalData.count, ExtensionBridge.maximumPayloadBytes)
        guard case .revoked(let advanced) = await bridge.revoke(
            configurationKey: pinned.request.configurationKey, provider: .solana,
            attempt: attempt(for: 60_071), expected: current.version, profileIdentifier: nil
        ) else { return XCTFail("Expected Solana revision to gain a digit") }
        XCTAssertEqual(advanced.version.revisions.ethereum, current.version.revisions.ethereum)
        XCTAssertEqual(advanced.version.revisions.solana, 10)
        var boundRaw = raw
        let boundVersion = RequestAuthorityVersion(context: advanced.version.context, revisions: advanced.version.revisions)
        boundRaw["authority"] = boundVersion.json
        XCTAssertEqual(try XCTUnwrap(ExtensionBridge.payloadData(boundRaw, options: [.sortedKeys])).count,
                       ExtensionBridge.maximumPayloadBytes + 1)
        let original = try Data(contentsOf: defaultProfileURL)
        let rejectingWriter = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in
            XCTFail("Oversized bound requests must not write the profile")
            throw Failure.injectedWrite
        }
            })
        guard case .rejected = await rejectingWriter.enqueue(
            ingress: oversizedAfterBinding.ingress, profileIdentifier: nil
        ) else { return XCTFail("Expected oversized bound payload to be rejected") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        guard case .snapshot(let readable) = await bridge.configurationSnapshot(
            configurationKey: pinned.request.configurationKey, profileIdentifier: nil
        ), case .found = await bridge.load(handle: pinnedHandle) else {
            return XCTFail("Rejected admission must preserve the readable profile")
        }
        XCTAssertEqual(readable.version, advanced.version)

        raw["body"] = ["address": "", "object": ["padding": String(repeating: "x", count: paddingCount - 1)]]
        let exactlyAtLimitAfterBinding = try authorityFixture(raw)
        let admitted = try accepted(await bridge.enqueue(
            ingress: exactlyAtLimitAfterBinding.ingress, profileIdentifier: nil
        ))
        guard case .found(let snapshot) = await bridge.load(handle: admitted.handle) else {
            return XCTFail("A bound payload exactly at the limit must remain readable")
        }
        XCTAssertEqual(snapshot.request?.authority, boundVersion)
    }

    func testNativeClaimExpiresWhenProfileReadCrossesAdmissionDeadline() async throws {
        let callbackClock = clock!
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_080)
        let fixture = try makeTransactionFixture(id: 60_081, admissionDeadline: clock.date.addingTimeInterval(1))
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let owner = storedRequestNativeOwner()
        let receipt = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
        )
        XCTAssertEqual(receipt, .persisted)
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-0.01))
        let approvedAt = clock.date
        let consent = try await nativeConsent(handle: admission.handle, approvedAt: approvedAt)
        let writes = LockedTestValue(0)
        let claimingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                writes.withValue { $0 += 1 }
                let profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil
                ) as? [String: Any])
                let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                let record = try XCTUnwrap(records.first { $0["id"] as? Int == fixture.request.id })
                let state = try XCTUnwrap(record["state"] as? [String: Any])
                XCTAssertNotNil(state["completed"], "Expiry must be written instead of an invalid execution context")
                try baseIO.replace(data, url)
            }
                io.readSnapshot = { url, maximumBytes in
                let result = baseIO.readSnapshot(url, maximumBytes)
                callbackClock.setDate(fixture.request.admissionDeadline.addingTimeInterval(0.01))
                return result
            }
            }
        )
        let result = await claimingWriter.claimNativeExecution(consent: consent)
        XCTAssertEqual(result, .responded)
        XCTAssertEqual(writes.value, 1)
        let delivery = try await deliveredAuthority(admission.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int,
                       ProviderResponseError.userRejectedCode)
        guard case .snapshot(let readable) = await bridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expired claiming must preserve the readable profile") }
        XCTAssertEqual(readable.ethereumAccount, account)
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

    @MainActor
    func testEthereumGrantReclaimsUnusedAuthorityAtByteLimit() async throws {
        try await assertGrantReclaimsUnusedAuthorityAtByteLimit(authorityTestAccount())
    }

    @MainActor
    func testSolanaGrantReclaimsUnusedAuthorityAtByteLimit() async throws {
        try await assertGrantReclaimsUnusedAuthorityAtByteLimit(.init(
            walletID: "solana-wallet", coin: .solana, normalizedAddress: String(repeating: "1", count: 32),
            derivationPath: "m/44'/501'/0'/0'"
        ))
    }

    func testRevocationReclaimsUnusedAuthorityAtByteLimitAndPreservesProtectedOrigins() async throws {
        let key = "https://wallet.example"
        guard case .snapshot = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected profile bootstrap")
        }
        let initial = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        for protected in [false, true] {
            var profile = initial
            profile.authoritySequence = 400
            profile.origins = try authorityOriginsAtByteLimit(
                preserving: [key: .init(revisions: ExtensionRequestProfile.revisions(ethereum: 0, solana: 0))],
                fillerAccount: protected ? authorityTestAccount() : nil
            )
            let before = ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: key)
            let victimKey = try XCTUnwrap(profile.origins.keys.filter { $0 != key }.sorted().first)
            let victim = ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: victimKey)
            var candidate = profile.origins
            candidate[key]?.revisions = ExtensionRequestProfile.revisions(ethereum: 401, solana: 0)
            XCTAssertGreaterThan(try ExtensionRequestProfileCodec.encode(candidate).count, ExtensionRequestProfile.maximumAuthorityBytes)
            let original = try ExtensionRequestProfileCodec.encode(profile)
            try original.write(to: defaultProfileURL, options: .atomic)
            let result = await bridge.revoke(
                configurationKey: key, provider: .ethereum, attempt: attempt(for: 61_400),
                expected: before.version, profileIdentifier: nil
            )
            if protected {
                guard case .unavailable = result else {
                    return XCTFail("Authority growth must fail when every other origin has a grant")
                }
                XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
                guard case .snapshot(let unchanged) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
                    return XCTFail("Rejected revocation must preserve a readable profile")
                }
                XCTAssertEqual(unchanged.version.context, before.version.context)
                XCTAssertEqual(unchanged.version.revisions, before.version.revisions)
            } else {
                guard case .revoked(let revoked) = result,
                      case .snapshot(let readable) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil),
                      case .stale(let evicted) = await bridge.revoke(
                        configurationKey: victimKey, provider: .ethereum, attempt: attempt(for: 61_401),
                        expected: victim.version, profileIdentifier: nil
                      ) else { return XCTFail("Revocation must reclaim unused authority and fence the evicted origin") }
                XCTAssertEqual(revoked.version.context, before.version.context)
                XCTAssertEqual(revoked.version.revisions.ethereum, 401)
                XCTAssertEqual(revoked.version.revisions.solana, before.version.revisions.solana)
                XCTAssertEqual(readable.version, revoked.version)
                XCTAssertGreaterThan(evicted.version.revisions.ethereum, victim.version.revisions.ethereum)
                let persisted = try PropertyListDecoder().decode(
                    ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
                )
                XCTAssertNil(persisted.origins[victimKey])
                XCTAssertNotNil(persisted.origins[key])
                XCTAssertEqual(persisted.mutationReceipts.count, 1)
                XCTAssertLessThanOrEqual(try ExtensionRequestProfileCodec.encode(persisted.origins).count,
                                         ExtensionRequestProfile.maximumAuthorityBytes)
            }
        }
    }

    func testWalletSourceMutationSerializesPreparationAndWritesWithoutRevocation() throws {
        let store = removalStore()
        let competing = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            crossProcessLockTimeoutNanoseconds: 0, crossProcessLockPollNanoseconds: 0
        ))
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        var source = ["original"]
        let competingPreparations = LockedTestValue(0)
        let events = LockedTestValue([String]())
        let result = try store.perform(preparing: {
            events.withValue { $0.append("prepare") }
            XCTAssertFalse(try competingLock.tryAcquire())
            XCTAssertThrowsError(try competing.perform(preparing: {
                competingPreparations.withValue { $0 += 1 }
                return PreparedWalletSourceMutation(payload: source + ["competing"], authorityRemovals: [])
            }, beforeCommit: {}, commit: { source = $0 }))
            XCTAssertEqual(competingPreparations.value, 0)
            return PreparedWalletSourceMutation(payload: source + ["added"], authorityRemovals: [.accounts([])])
        }, beforeCommit: {
            events.withValue { $0.append("invalidate") }
            XCTAssertFalse(try competingLock.tryAcquire())
            XCTAssertEqual(source, ["original"])
        }, commit: { prepared in
            events.withValue { $0.append("commit") }
            XCTAssertFalse(try competingLock.tryAcquire())
            source = prepared
            return source.count
        })
        XCTAssertEqual(result, 2)
        XCTAssertEqual(events.value, ["prepare", "invalidate", "commit"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("profiles-v9").path))
        try competing.perform(preparing: {
            competingPreparations.withValue { $0 += 1 }
            XCTAssertEqual(source, ["original", "added"])
            return PreparedWalletSourceMutation(payload: source + ["competing"], authorityRemovals: [])
        }, beforeCommit: {}, commit: { source = $0 })
        XCTAssertEqual(competingPreparations.value, 1)
        XCTAssertEqual(source, ["original", "added", "competing"])
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testWalletSourcePreparationFailureReleasesLockWithoutRevokingAuthority() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_980)
        let before = try await removalSnapshot()
        let store = removalStore()
        XCTAssertThrowsError(try store.perform(preparing: { () throws -> PreparedWalletSourceMutation<Void> in
            throw Failure.expectedValue
        }, beforeCommit: {
            XCTFail("Rejected preparation must not invalidate the source")
        }, commit: { _ in
            XCTFail("Rejected preparation must not write the source")
        }))
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        XCTAssertEqual(after.version, before.version)
        let result = try store.perform(
            preparing: { PreparedWalletSourceMutation(payload: 42, authorityRemovals: []) },
            beforeCommit: {},
            commit: { $0 }
        )
        XCTAssertEqual(result, 42)
    }

    func testWalletSourceInvalidationFailurePreservesAuthorityAndSource() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_979)
        let before = try await removalSnapshot()
        let store = removalStore()
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let sourceWrites = LockedTestValue(0)
        XCTAssertThrowsError(try store.perform(preparing: {
            PreparedWalletSourceMutation(payload: (), authorityRemovals: [.accounts([account])])
        }, beforeCommit: {
            XCTAssertFalse(try competingLock.tryAcquire())
            throw Failure.injectedWrite
        }, commit: { _ in sourceWrites.withValue { $0 += 1 } }))
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        XCTAssertEqual(after.version, before.version)
        XCTAssertEqual(sourceWrites.value, 0)
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testWalletSourceTransactionRevokesMultipleScopesBeforeWritingSource() async throws {
        let ethereum = authorityTestAccount()
        let solana = WalletAccountDescriptor(walletID: "another-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(ethereum, id: 62_981)
        _ = try await grantAuthority(solana, id: 62_982)
        let store = removalStore()
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let sourceWrites = LockedTestValue(0)
        try store.perform(preparing: {
            XCTAssertFalse(try competingLock.tryAcquire())
            return PreparedWalletSourceMutation(
                payload: (),
                authorityRemovals: [.accounts([ethereum]), .wallet(id: solana.walletID)]
            )
        }, beforeCommit: {
            XCTAssertFalse(try competingLock.tryAcquire())
        }, commit: { _ in
            XCTAssertFalse(try competingLock.tryAcquire())
            sourceWrites.withValue { $0 += 1 }
        })
        let after = try await removalSnapshot()
        XCTAssertEqual(sourceWrites.value, 1)
        XCTAssertNil(after.ethereumAccount)
        XCTAssertNil(after.solanaAccount)
        XCTAssertTrue(try competingLock.tryAcquire())
        competingLock.release()
    }

    func testScopedRevocationFailurePreventsSourceWriteAndReleasesTransactionLock() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_983)
        let store = removalStore(configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let preparations = LockedTestValue(0)
        let writes = LockedTestValue(0)
        XCTAssertThrowsError(try store.perform(preparing: {
            preparations.withValue { $0 += 1 }
            return PreparedWalletSourceMutation(payload: (), authorityRemovals: [.accounts([account])])
        }, beforeCommit: {}, commit: { _ in
            writes.withValue { $0 += 1 }
        }))
        XCTAssertEqual(preparations.value, 1)
        XCTAssertEqual(writes.value, 0, "SECURITY-MUTATION[revocation.before-source-write]")
        let after = try await removalSnapshot()
        XCTAssertEqual(after.ethereumAccount, account)
        let result = try removalStore().perform(
            preparing: { PreparedWalletSourceMutation(payload: 42, authorityRemovals: []) },
            beforeCommit: {},
            commit: { $0 }
        )
        XCTAssertEqual(result, 42)
    }

    func testAccountRemovalMatchesExactIdentityAcrossProfilesAndWalletRemovalClearsRemainingGrants() async throws {
        let account = authorityTestAccount()
        let otherWallet = WalletAccountDescriptor(walletID: "other-wallet", coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: account.derivationPath)
        let otherPath = WalletAccountDescriptor(walletID: account.walletID, coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: "m/44'/60'/0'/0/1")
        let solana = WalletAccountDescriptor(walletID: account.walletID, coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        let secondProfile = UUID()
        let otherWalletProfile = UUID()
        let otherPathProfile = UUID()
        let original = try await grantAuthority(account, id: 63_000, chainId: "0xa")
        _ = try await grantAuthority(solana, id: 63_001)
        _ = try await grantAuthority(account, id: 63_002, profileIdentifier: secondProfile, host: "second.example")
        _ = try await grantAuthority(otherWallet, id: 63_003, profileIdentifier: otherWalletProfile)
        _ = try await grantAuthority(otherPath, id: 63_004, profileIdentifier: otherPathProfile)
        let before = try await removalSnapshot()
        let store = removalStore()
        let sourceMutations = LockedTestValue(0)
        try store.withRevokedWalletAuthority(matching: .accounts([account])) {
            sourceMutations.withValue { $0 += 1 }
            let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
            XCTAssertFalse(try competingLock.tryAcquire())
            competingLock.release()
        }
        XCTAssertEqual(sourceMutations.value, 1)
        let after = try await removalSnapshot()
        XCTAssertNil(after.ethereumAccount)
        XCTAssertEqual(after.solanaAccount, solana)
        XCTAssertEqual(after.ethereumChainId, "0xa")
        XCTAssertEqual(after.version.context, before.version.context)
        XCTAssertGreaterThan(after.version.revisions.ethereum, before.version.revisions.ethereum)
        XCTAssertEqual(after.version.revisions.solana, before.version.revisions.solana)
        let second = try await removalSnapshot(profileIdentifier: secondProfile, host: "second.example")
        let unrelated = try await removalSnapshot(profileIdentifier: otherWalletProfile)
        let alternate = try await removalSnapshot(profileIdentifier: otherPathProfile)
        XCTAssertNil(second.ethereumAccount)
        XCTAssertEqual(unrelated.ethereumAccount, otherWallet)
        XCTAssertEqual(alternate.ethereumAccount, otherPath)
        let replay = try await deliveredAuthority(original.handle)
        XCTAssertEqual(replay.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual((replay.state["ethereum"] as? [String: String])?["address"], "")

        try store.withRevokedWalletAuthority(matching: .accounts([account])) {}
        let repeated = try await removalSnapshot()
        XCTAssertEqual(repeated.version, after.version)
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        let removedWallet = try await removalSnapshot()
        let removedPath = try await removalSnapshot(profileIdentifier: otherPathProfile)
        let retainedWallet = try await removalSnapshot(profileIdentifier: otherWalletProfile)
        XCTAssertNil(removedWallet.solanaAccount)
        XCTAssertNil(removedPath.ethereumAccount)
        XCTAssertEqual(retainedWallet.version, unrelated.version)
        XCTAssertEqual(retainedWallet.ethereumAccount, otherWallet)
    }

    @MainActor
    func testWalletRemovalFencesSigningAndUncommittedSelectionsButKeepsBroadcastAndCompletedResults() async throws {
        let account = authorityTestAccount()
        let grant = try await grantAuthority(account, id: 63_010)
        let pending = try await admittedSigning(account, id: 63_011)
        let claimed = try await admittedSigning(account, id: 63_012)
        let claim = try approvalClaim(await bridge.claim(handle: claimed.handle))
        let permit = try await reviewedExecution(claim)
        let broadcast = try await admittedBroadcast(account, id: 63_013)
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let broadcastPermit = try await reviewedExecution(broadcastClaim)
        let checkpoint = await prepareReviewedBroadcast(broadcastPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let selection = try makeFixture(id: 63_014, name: "requestAccounts", host: "selection.example")
        let selectionHandle = try accepted(await bridge.enqueue(ingress: selection.ingress, profileIdentifier: nil)).handle
        let selectionClaim = try approvalClaim(await bridge.claim(handle: selectionHandle))
        let selectionPermit = try await reviewedExecution(selectionClaim, accounts: [account])
        let native = try makeFixture(id: 63_015, name: "requestAccounts", host: "native.example")
        let nativeHandle = try accepted(await bridge.enqueue(ingress: native.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: nativeHandle)
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: nativeHandle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        let manual = try makeManualFixture(id: 63_016, enqueueAttempt: attempt(for: 63_016), latestConfigurations: [],
            host: "manual.example", configurationKey: "https://manual.example")
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let solanaTemplate = try makeFixture(id: 63_017, host: "solana.example")
        var solanaRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: solanaTemplate.ingress.canonicalData) as? [String: Any])
        solanaRaw["name"] = "connect"
        solanaRaw["provider"] = "solana"
        solanaRaw["body"] = ["publicKey": "", "object": [:]]
        let solana = try authorityFixture(solanaRaw)
        let solanaHandle = try accepted(await bridge.enqueue(ingress: solana.ingress, profileIdentifier: nil)).handle

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        for handle in [pending.handle, claimed.handle, selectionHandle, nativeHandle, manualHandle, solanaHandle] {
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        _ = await completeReviewedExecution(selectionPermit, in: bridge)
        _ = await completeReviewedExecution(permit, in: bridge)
        let selectionState = try await removalSnapshot(host: "selection.example")
        XCTAssertNil(selectionState.ethereumAccount)
        let broadcastCompletion = await completeReviewedExecution(broadcastPermit, in: bridge)
        XCTAssertEqual(broadcastCompletion, .persisted)
        let broadcastDelivery = try await deliveredAuthority(broadcast.handle)
        XCTAssertEqual(broadcastDelivery.response["approvalCommitted"] as? Bool, true)
        let completedGrant = try await deliveredAuthority(grant.handle)
        XCTAssertEqual(completedGrant.response["kind"] as? String, "result")
    }

    func testWalletRemovalPreservesWarmConnectionsForUnrelatedEthereumAndSolanaGrants() async throws {
        let removedAccount = authorityTestAccount()
        let ethereum = WalletAccountDescriptor(walletID: "retained-ethereum-wallet", coin: .ethereum,
            normalizedAddress: "0x0000000000000000000000000000000000000043", derivationPath: "m/44'/60'/0'/0/0")
        let solana = WalletAccountDescriptor(walletID: "retained-solana-wallet", coin: .solana,
            normalizedAddress: String(repeating: "1", count: 32), derivationPath: "m/44'/501'/0'/0'")
        _ = try await grantAuthority(removedAccount, id: 63_060, host: "removed.example")
        _ = try await grantAuthority(ethereum, id: 63_061)
        _ = try await grantAuthority(solana, id: 63_062)
        let before = try await removalSnapshot()
        let ethereumRequest = try makeFixture(id: 63_063, name: "requestAccounts")
        let ethereumHandle = try accepted(await bridge.enqueue(ingress: ethereumRequest.ingress, profileIdentifier: nil)).handle
        let solanaTemplate = try makeFixture(id: 63_064)
        var solanaRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: solanaTemplate.ingress.canonicalData) as? [String: Any])
        solanaRaw["name"] = "connect"
        solanaRaw["provider"] = "solana"
        solanaRaw["body"] = ["publicKey": solana.normalizedAddress, "object": [:]]
        let solanaRequest = try authorityFixture(solanaRaw)
        let solanaHandle = try accepted(await bridge.enqueue(ingress: solanaRequest.ingress, profileIdentifier: nil)).handle

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: removedAccount.walletID)) {}
        for (handle, account) in [(ethereumHandle, ethereum), (solanaHandle, solana)] {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("An unrelated warm connection must remain available")
            }
            XCTAssertEqual(snapshot.phase, .queued)
            XCTAssertEqual(snapshot.request?.authorizedAccount, account)
            let current = await bridge.authorityIsCurrent(handle: handle)
            XCTAssertTrue(current)
        }
        let after = try await removalSnapshot()
        XCTAssertEqual(after.version, before.version)
        XCTAssertEqual(after.ethereumAccount, ethereum)
        XCTAssertEqual(after.solanaAccount, solana)
    }

    func testWalletRemovalRequiresReconnectEvenWhenTheIdenticalDescriptorReturns() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_020)
        let before = try Data(contentsOf: defaultProfileURL)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        let removed = try await removalSnapshot()
        let signing = try makeFixture(id: 63_021, name: "signPersonalMessage")
        guard case .unauthorized = await bridge.enqueue(ingress: signing.ingress, profileIdentifier: nil) else {
            return XCTFail("Returning the same wallet must not restore its old grant")
        }
        _ = try await grantAuthority(account, id: 63_022)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        XCTAssertGreaterThan(reconnected.version.revisions.ethereum, removed.version.revisions.ethereum)
    }

    @MainActor
    func testRemovalBeforeBroadcastCheckpointPreventsSubmission() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_070)
        let signing = try await admittedBroadcast(account, id: 63_071)
        let claim = try approvalClaim(await bridge.claim(handle: signing.handle))
        let permit = try await reviewedExecution(claim)
        defer { permit.releaseLease() }
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {}
        let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(checkpoint, .ownershipLost)
        let delivered = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((delivered.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testLostRevocationHistoryResetsGrantsLazilyWithoutDiscardingJournal() async throws {
        let account = authorityTestAccount()
        for (index, corrupt) in [false, true].enumerated() {
            let baseID = 63_100 + index * 10
            let dormantID = UUID()
            let connected = try await grantAuthority(account, id: baseID)
            _ = try await grantAuthority(account, id: baseID + 1, profileIdentifier: dormantID)
            let pending = try await admittedSigning(account, id: baseID + 2)
            let broadcast = try await admittedBroadcast(account, id: baseID + 3)
            let claim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
            let permit = try await reviewedExecution(claim)
            defer { permit.releaseLease() }
            let recovery = permit.recoveryResponse
            let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
            XCTAssertEqual(checkpoint, .persisted)
            let originalReply = try await deliveredAuthority(connected.handle)
            let before = try await removalSnapshot()
            let dormantData = try Data(contentsOf: profileURL(dormantID))
            let oldEpoch = try storedRevocationLedger().cursor.epoch
            if corrupt {
                try Data("damaged ledger".utf8).write(to: revocationLedgerURL)
            } else {
                try FileManager.default.removeItem(at: revocationLedgerURL)
            }

            let reset = try await removalSnapshot()
            XCTAssertNil(reset.ethereumAccount)
            XCTAssertEqual(reset.version.context, before.version.context)
            XCTAssertGreaterThan(reset.version.revisions.ethereum, before.version.revisions.ethereum)
            XCTAssertNotEqual(try storedRevocationLedger().cursor.epoch, oldEpoch)
            XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantData)
            let pendingReply = try await deliveredAuthority(pending.handle)
            XCTAssertEqual((pendingReply.response["error"] as? [String: Any])?["code"] as? Int, 4100)
            let completedReply = try await deliveredAuthority(connected.handle)
            XCTAssertTrue(NSDictionary(dictionary: originalReply.response).isEqual(to: completedReply.response))
            let completion = await completeReviewedExecution(permit, in: bridge)
            XCTAssertEqual(completion, .persisted)
            let broadcastReply = try await deliveredAuthority(broadcast.handle)
            XCTAssertTrue(NSDictionary(dictionary: recovery.json(messages: .testingEnglish)).isEqual(to: broadcastReply.response))
            let dormant = try await removalSnapshot(profileIdentifier: dormantID)
            XCTAssertNil(dormant.ethereumAccount)
        }
    }

    @MainActor
    func testRevocationCapacityRolloverDisconnectsProfilesAndRetiresReviewsWithoutDiscardingJournal() async throws {
        let account = authorityTestAccount()
        let dormantID = UUID()
        let connected = try await grantAuthority(account, id: 63_160)
        _ = try await grantAuthority(account, id: 63_161, profileIdentifier: dormantID)
        let signing = try await admittedSigning(account, id: 63_162)
        let signingClaim = try approvalClaim(await bridge.claim(handle: signing.handle))
        let signingApproval = try reviewedApproval(signingClaim)
        XCTAssertTrue(signingClaim.adoptForExecution())
        defer { signingClaim.releaseUnapproved() }

        let connection = try makeConnectionFixture(id: 63_163, provider: .ethereum, host: "new.example")
        let connectionHandle = try accepted(await bridge.enqueue(ingress: connection.ingress, profileIdentifier: nil)).handle
        let connectionClaim = try approvalClaim(await bridge.claim(handle: connectionHandle))
        let connectionApproval = try reviewedApproval(connectionClaim, accounts: [account])
        XCTAssertTrue(connectionClaim.adoptForExecution())
        defer { connectionClaim.releaseUnapproved() }

        let manual = try makeManualFixture(id: 63_164, enqueueAttempt: attempt(for: 63_164))
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let manualClaim = try approvalClaim(await bridge.claim(handle: manualHandle))
        let manualApproval = try reviewedApproval(manualClaim, accounts: [account])
        XCTAssertTrue(manualClaim.adoptForExecution())
        defer { manualClaim.releaseUnapproved() }

        let broadcast = try await admittedBroadcast(account, id: 63_165)
        let broadcastClaim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let execution = try await reviewedExecution(broadcastClaim)
        defer { execution.releaseLease() }
        let checkpoint = await prepareReviewedBroadcast(execution, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let originalReply = try await deliveredAuthority(connected.handle)
        let before = try await removalSnapshot()
        let activeBytes = try Data(contentsOf: defaultProfileURL)
        let dormantBytes = try Data(contentsOf: profileURL(dormantID))
        let oldEpoch = try storedRevocationLedger().epoch
        var full = WalletAuthorityRevocationLedger(epoch: oldEpoch)
        try full.record((0..<WalletAuthorityRevocationLedger.maximumEntries).map { .wallet(id: "history-\($0)") })
        try full.encoded().write(to: revocationLedgerURL)

        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "newly-removed-wallet")) {}
        let replacement = try storedRevocationLedger()
        XCTAssertNotEqual(replacement.epoch, oldEpoch)
        XCTAssertEqual(replacement.sequence, 1)
        XCTAssertEqual(replacement.walletRemovals, [.init(walletID: "newly-removed-wallet", sequence: 1)])
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), activeBytes)
        XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantBytes)

        let reset = try await removalSnapshot()
        XCTAssertNil(reset.ethereumAccount)
        XCTAssertEqual(reset.ethereumChainId, before.ethereumChainId)
        XCTAssertEqual(reset.version.context, before.version.context)
        XCTAssertGreaterThan(reset.version.revisions.ethereum, before.version.revisions.ethereum)
        for (claim, approval) in [(signingClaim, signingApproval), (connectionClaim, connectionApproval), (manualClaim, manualApproval)] {
            guard case .ownershipLost = removalStore().authorize(claim: claim, approval: approval) else {
                return XCTFail("Pre-rollover reviews must not authorize execution")
            }
            let reply = try await deliveredAuthority(claim.handle)
            XCTAssertEqual((reply.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        }
        let completed = try await deliveredAuthority(connected.handle)
        XCTAssertTrue(NSDictionary(dictionary: completed.response).isEqual(to: originalReply.response))
        let completion = await completeReviewedExecution(execution, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let recovered = try await deliveredAuthority(broadcast.handle)
        XCTAssertTrue(NSDictionary(dictionary: recovered.response).isEqual(to: execution.recoveryResponse.json(messages: .testingEnglish)))
        guard case .responded = await bridge.claim(handle: broadcast.handle) else {
            return XCTFail("Committed broadcasts must not receive another execution claim")
        }
        XCTAssertEqual(try Data(contentsOf: profileURL(dormantID)), dormantBytes)
        let dormant = try await removalSnapshot(profileIdentifier: dormantID)
        XCTAssertNil(dormant.ethereumAccount)
    }

    @MainActor
    func testOversizedLedgerLeavesPermissionsAndCommittedBroadcastJournalUntouched() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_170)
        let broadcast = try await admittedBroadcast(account, id: 63_171)
        let claim = try approvalClaim(await bridge.claim(handle: broadcast.handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        let checkpoint = await prepareReviewedBroadcast(execution, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let profileBytes = try Data(contentsOf: defaultProfileURL)
        let ledgerBytes = Data(repeating: 0, count: WalletAuthorityRevocationLedger.maximumEncodedBytes + 1)
        try ledgerBytes.write(to: revocationLedgerURL)
        for _ in 0..<2 {
            guard case .unavailable = removalStore().configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: nil
            ) else { return XCTFail("Oversized history must remain unavailable") }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), profileBytes)
            XCTAssertEqual(try Data(contentsOf: revocationLedgerURL), ledgerBytes)
        }
    }

    func testUnreadableOrUnsafeRevocationHistoryBlocksSourceWithoutOverwritingIt() throws {
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "old-wallet")) {}
        let original = try Data(contentsOf: revocationLedgerURL)
        let sourceWrites = LockedTestValue(0)
        let unreadable = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.readSnapshot = { _, _ in .unavailable }
            }
        ))
        XCTAssertThrowsError(try unreadable.withRevokedWalletAuthority(matching: .wallet(id: "new-wallet")) {
            sourceWrites.withValue { $0 += 1 }
        })
        XCTAssertEqual(try Data(contentsOf: revocationLedgerURL), original)

        let target = rootURL.appendingPathComponent("preserved-ledger")
        try FileManager.default.moveItem(at: revocationLedgerURL, to: target)
        try FileManager.default.createSymbolicLink(at: revocationLedgerURL, withDestinationURL: target)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .wallet(id: "new-wallet")) {
            sourceWrites.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceWrites.value, 0)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: revocationLedgerURL.path), target.path)
    }

    func testFutureRevocationCursorBlocksOnlyItsProfileAndDoesNotPreventRemoval() async throws {
        let account = authorityTestAccount()
        let other = WalletAccountDescriptor(walletID: "retained-wallet", coin: account.coin,
            normalizedAddress: account.normalizedAddress, derivationPath: account.derivationPath)
        let otherProfile = UUID()
        _ = try await grantAuthority(account, id: 63_130)
        _ = try await grantAuthority(other, id: 63_131, profileIdentifier: otherProfile)
        let before = try await removalSnapshot(profileIdentifier: otherProfile)
        let ledger = try storedRevocationLedger()
        var damaged = try storedProfile()
        var cursor = try XCTUnwrap(damaged["revocationCursor"] as? [String: Any])
        cursor["sequence"] = ledger.sequence + 10
        damaged["revocationCursor"] = cursor
        let damagedData = try PropertyListSerialization.data(fromPropertyList: damaged, format: .binary, options: 0)
        try damagedData.write(to: defaultProfileURL)
        let removed = LockedTestValue(false)
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) { removed.value = true }
        XCTAssertTrue(removed.value)
        guard case .unavailable = await bridge.configurationSnapshot(
            configurationKey: "https://wallet.example", profileIdentifier: nil
        ) else { return XCTFail("A future cursor must never be rewound") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), damagedData)
        XCTAssertEqual(try storedRevocationLedger().cursor.epoch, ledger.cursor.epoch)
        let retained = try await removalSnapshot(profileIdentifier: otherProfile)
        XCTAssertEqual(retained.version, before.version)
        XCTAssertEqual(retained.ethereumAccount, other)
    }

    func testFailedSourceMutationRevokesAgainAfterFreshConsent() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_140)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {
            throw Failure.injectedWrite
        })
        let removed = try await removalSnapshot()
        XCTAssertNil(removed.ethereumAccount)
        _ = try await grantAuthority(account, id: 63_141)
        let reconnected = try await removalSnapshot()
        XCTAssertEqual(reconnected.ethereumAccount, account)
        try removalStore().withRevokedWalletAuthority(matching: .accounts([account])) {}
        let removedAgain = try await removalSnapshot()
        XCTAssertNil(removedAgain.ethereumAccount)
        XCTAssertGreaterThan(removedAgain.version.revisions.ethereum, reconnected.version.revisions.ethereum)
    }

    func testWalletRemovalDoesNotReadOrPrepareProfileDirectories() throws {
        let callbackLedgerURL = revocationLedgerURL
        let sourceMutations = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.replace = { data, url in
                XCTAssertEqual(url, callbackLedgerURL)
                try baseIO.replace(data, url)
            }
                io.readSnapshot = { url, maximumBytes in
                XCTAssertEqual(url, callbackLedgerURL)
                return baseIO.readSnapshot(url, maximumBytes)
            }
            }
        ))
        let result = try store.withRevokedWalletAuthority(matching: .wallet(id: "wallet")) {
            sourceMutations.withValue { $0 += 1 }
            return 42
        }
        XCTAssertEqual(result, 42)
        for name in ["profiles-v9", "operation-locks-v9"] {
            let url = rootURL.appendingPathComponent(name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try Data([1]).write(to: url)
        }
        try store.withRevokedWalletAuthority(matching: .wallet(id: "wallet")) {
            sourceMutations.withValue { $0 += 1 }
        }
        XCTAssertEqual(sourceMutations.value, 2)
        for name in ["profiles-v9", "operation-locks-v9"] {
            XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent(name)), Data([1]))
        }
    }

    func testWalletRemovalDefersCorruptAndUnsafeProfilesUntilTheyAreAccessed() async throws {
        let callbackLedgerURL = revocationLedgerURL
        let account = authorityTestAccount()
        let dormantID = UUID()
        _ = try await grantAuthority(account, id: 63_030, profileIdentifier: dormantID)
        let dormantURL = profileURL(dormantID)
        let original = try Data(contentsOf: dormantURL)
        let before = try await removalSnapshot(profileIdentifier: dormantID)
        try Data([1]).write(to: dormantURL)
        let unsafeURL = profileURL(UUID())
        try FileManager.default.createSymbolicLink(at: unsafeURL, withDestinationURL: dormantURL)
        let sourceMutations = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
                guard url == callbackLedgerURL else { return .unavailable }
                return baseIO.readSnapshot(url, maximumBytes)
            }
            }
        ))
        try store.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        XCTAssertEqual(sourceMutations.value, 1)
        XCTAssertEqual(try Data(contentsOf: dormantURL), Data([1]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: unsafeURL.path), dormantURL.path)
        try original.write(to: dormantURL, options: .atomic)
        let after = try await removalSnapshot(profileIdentifier: dormantID)
        XCTAssertNil(after.ethereumAccount)
        XCTAssertEqual(after.version.context, before.version.context)
        XCTAssertGreaterThan(after.version.revisions.ethereum, before.version.revisions.ethereum)
    }

    func testLedgerFailureBlocksSourceAndProfileCatchUpFailureCannotSkipRevocation() async throws {
        let callbackLedgerURL = revocationLedgerURL
        let callbackProfileURL = defaultProfileURL
        let account = authorityTestAccount()
        let secondProfile = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        _ = try await grantAuthority(account, id: 63_040)
        _ = try await grantAuthority(account, id: 63_041, profileIdentifier: secondProfile)
        let originalDefault = try Data(contentsOf: defaultProfileURL)
        let originalSecond = try Data(contentsOf: profileURL(secondProfile))
        let sourceMutations = LockedTestValue(0)
        let failingStore = removalStore(configureIO: { io in
                io.replace = { _, url in
            XCTAssertEqual(url, callbackLedgerURL)
            throw Failure.injectedWrite
        }
            })
        XCTAssertThrowsError(try failingStore.withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {
            sourceMutations.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceMutations.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        XCTAssertEqual(try Data(contentsOf: profileURL(secondProfile)), originalSecond)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        XCTAssertEqual(sourceMutations.value, 1)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        XCTAssertEqual(try Data(contentsOf: profileURL(secondProfile)), originalSecond)

        let unavailable = removalStore(configureIO: { io in
                io.replace = { _, url in
            XCTAssertEqual(url, callbackProfileURL)
            throw Failure.injectedWrite
        }
            })
        guard case .unavailable = unavailable.configurationSnapshot(configurationKey: "https://wallet.example", profileIdentifier: nil) else {
            return XCTFail("Failed catch-up must not expose authority")
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalDefault)
        let retried = try await removalSnapshot(profileIdentifier: secondProfile)
        let fullyRemoved = try await removalSnapshot()
        let repeated = try await removalSnapshot()
        XCTAssertNil(retried.ethereumAccount)
        XCTAssertNil(fullyRemoved.ethereumAccount)
        XCTAssertEqual(repeated.version, fullyRemoved.version)
    }

    func testWalletRemovalConfirmsLedgerDurabilityAndKeepsRevocationWhenSourceFails() async throws {
        _ = try authorityVersion("https://empty.example")
        let sourceMutations = LockedTestValue(0)
        let failingStore = removalStore(configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
            try baseIO.replace(data, url)
            throw Failure.injectedWrite
        }
                io.synchronizePublishedFile = { _ in throw Failure.injectedWrite }
            })
        XCTAssertThrowsError(try failingStore.withRevokedWalletAuthority(matching: .wallet(id: "absent-wallet")) {
            sourceMutations.withValue { $0 += 1 }
        })
        XCTAssertEqual(sourceMutations.value, 0)
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 63_050)
        XCTAssertThrowsError(try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {
            sourceMutations.withValue { $0 += 1 }
            throw Failure.injectedWrite
        })
        let removed = try await removalSnapshot()
        XCTAssertNil(removed.ethereumAccount)
        try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) { sourceMutations.withValue { $0 += 1 } }
        let retried = try await removalSnapshot()
        XCTAssertEqual(sourceMutations.value, 2)
        XCTAssertEqual(retried.version, removed.version)
    }

    private func removalStore(
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) -> ExtensionRequestFileStore {
        ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }, systemUptime: configurationUptime,
                fileIO: approvalStoreIO(directoryBoundary: rootURL, configure: configureIO)
            ))
    }

    private func removalSnapshot(profileIdentifier: UUID? = nil, host: String = "wallet.example") async throws -> RequestAuthoritySnapshot {
        guard case .snapshot(let snapshot) = await bridge.configurationSnapshot(
            configurationKey: "https://\(host)", profileIdentifier: profileIdentifier
        ) else { throw Failure.expectedValue }
        return snapshot
    }

    private func authorityTestAccount() -> WalletAccountDescriptor {
        .init(walletID: "native-store-wallet", coin: .ethereum,
              normalizedAddress: "0x0000000000000000000000000000000000000042", derivationPath: "m/44'/60'/0'/0/0")
    }

    private func authorityFixture(_ object: [String: Any]) throws -> Fixture {
        let request = try XCTUnwrap(SafariRequest(json: object))
        let testClock = try XCTUnwrap(clock)
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request, rawObject: object, responseOwner: testDocumentResponseOwner,
            receivedAt: .init(clock: { testClock.date }, monotonicClock: { testClock.instant })
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    private func authorityOriginsAtByteLimit(
        preserving retained: [String: ExtensionRequestProfile.OriginState],
        fillerAccount: WalletAccountDescriptor? = nil
    ) throws -> [String: ExtensionRequestProfile.OriginState] {
        func originKey(_ index: Int, length: Int) -> String {
            var key = "file:///tmp/\(index)/"
            while key.utf8.count + 235 < length {
                key += String(repeating: "%E4%B8%AD", count: 26) + "/"
            }
            let remaining = length - key.utf8.count
            return key + String(repeating: "%E4%B8%AD", count: remaining / 9) +
                String(repeating: "b", count: remaining % 9)
        }
        func origin(_ index: Int) -> ExtensionRequestProfile.OriginState {
            .init(ethereumAccount: fillerAccount,
                  revisions: ExtensionRequestProfile.revisions(ethereum: index + 1, solana: index))
        }
        func maximumLength(
            budget: Int,
            makeOrigins: (Int) -> [String: ExtensionRequestProfile.OriginState]
        ) throws -> Int {
            var lower = 1_000
            var upper = 3_000
            while lower < upper {
                let middle = (lower + upper + 1) / 2
                if try ExtensionRequestProfileCodec.encode(makeOrigins(middle)).count <= budget { lower = middle }
                else { upper = middle - 1 }
            }
            return lower
        }
        func baseOrigins(length: Int) -> [String: ExtensionRequestProfile.OriginState] {
            var origins = retained
            for index in 0..<399 { origins[originKey(index, length: length)] = origin(index) }
            return origins
        }
        let limit = ExtensionRequestProfile.maximumAuthorityBytes
        let ordinaryLength = try maximumLength(budget: limit - 2_000, makeOrigins: baseOrigins)
        let base = baseOrigins(length: ordinaryLength)
        func paddedOrigins(length: Int) -> [String: ExtensionRequestProfile.OriginState] {
            var origins = base
            origins[originKey(399, length: length)] = origin(399)
            return origins
        }
        let finalLength = try maximumLength(budget: limit, makeOrigins: paddedOrigins)
        let origins = paddedOrigins(length: finalLength)
        XCTAssertTrue(origins.keys.allSatisfy(ExtensionRequestProfile.validConfigurationKey))
        XCTAssertLessThanOrEqual(try ExtensionRequestProfileCodec.encode(origins).count, limit)
        return origins
    }

    @MainActor
    private func assertGrantReclaimsUnusedAuthorityAtByteLimit(_ account: WalletAccountDescriptor) async throws {
        let connected = authorityTestAccount()
        _ = try await grantAuthority(connected, id: 61_410, host: "connected.example")
        clock.setDate(clock.date.addingTimeInterval(3_601))
        await bridge.performMaintenance(profileIdentifier: nil)
        let pending = try makeFixture(id: 61_411, name: "requestAccounts", host: "pending.example")
        let pendingHandle = try accepted(await bridge.enqueue(ingress: pending.ingress, profileIdentifier: nil)).handle
        let receiptKey = "https://receipt.example"
        guard case .snapshot(let receiptBefore) = await bridge.configurationSnapshot(configurationKey: receiptKey, profileIdentifier: nil),
              case .revoked = await bridge.revoke(
                configurationKey: receiptKey, provider: .ethereum, attempt: attempt(for: 61_412),
                expected: receiptBefore.version, profileIdentifier: nil
              ) else { return XCTFail("Expected protected mutation receipt") }
        let provider: InpageProvider = account.coin == .ethereum ? .ethereum : .solana
        let target = try makeConnectionFixture(id: 61_413, provider: provider, host: "growing.example")
        let handle = try accepted(await bridge.enqueue(ingress: target.ingress, profileIdentifier: nil)).handle
        var profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        let protected = profile.origins
        profile.authoritySequence = 400
        profile.origins = try authorityOriginsAtByteLimit(preserving: protected)
        let victimKey = try XCTUnwrap(profile.origins.keys.filter { protected[$0] == nil }.sorted().first)
        let victim = ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: victimKey)
        var candidate = profile.origins
        let key = target.request.configurationKey
        if account.coin == .ethereum {
            candidate[key]?.ethereumAccount = account
            candidate[key]?.revisions = ExtensionRequestProfile.revisions(
                ethereum: 401, solana: target.ingress.authority.revisions.solana
            )
        } else {
            candidate[key]?.solanaAccount = account
            candidate[key]?.revisions = ExtensionRequestProfile.revisions(
                ethereum: target.ingress.authority.revisions.ethereum, solana: 401
            )
        }
        XCTAssertGreaterThan(try ExtensionRequestProfileCodec.encode(candidate).count, ExtensionRequestProfile.maximumAuthorityBytes)
        try ExtensionRequestProfileCodec.encode(profile).write(to: defaultProfileURL, options: .atomic)
        let completion = try await completeApprovedSelection(handle: handle, accounts: [account])
        XCTAssertEqual(completion, .persisted)
        guard case .snapshot(let granted) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil),
              case .found = await bridge.load(handle: pendingHandle),
              case .stale(let evicted) = await bridge.revoke(
                configurationKey: victimKey, provider: .ethereum, attempt: attempt(for: 61_414),
                expected: victim.version, profileIdentifier: nil
              ) else { return XCTFail("Grant must preserve pending authority and fence the evicted origin") }
        XCTAssertEqual(granted.version.context, target.ingress.authority.context)
        XCTAssertEqual(granted.version.revisions, candidate[key]?.revisions)
        XCTAssertEqual(account.coin == .ethereum ? granted.ethereumAccount : granted.solanaAccount, account)
        XCTAssertGreaterThan(evicted.version.revisions.ethereum, victim.version.revisions.ethereum)
        let pendingIsCurrent = await bridge.authorityIsCurrent(handle: pendingHandle)
        XCTAssertTrue(pendingIsCurrent)
        let persisted = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        XCTAssertNil(persisted.origins[victimKey])
        XCTAssertEqual(persisted.reclaimedAuthorityRevision, 402)
        XCTAssertLessThanOrEqual(try ExtensionRequestProfileCodec.encode(persisted.origins).count,
                                 ExtensionRequestProfile.maximumAuthorityBytes)
        XCTAssertEqual(try ExtensionRequestProfileCodec.encode(persisted.mutationReceipts),
                       try ExtensionRequestProfileCodec.encode(profile.mutationReceipts))
        for protectedKey in protected.keys where protectedKey != key {
            let before = ExtensionRequestProfile.authoritySnapshot(profile, configurationKey: protectedKey)
            let after = ExtensionRequestProfile.authoritySnapshot(persisted, configurationKey: protectedKey)
            XCTAssertEqual(after.version, before.version)
            XCTAssertEqual(after.ethereumAccount, before.ethereumAccount)
            XCTAssertEqual(after.solanaAccount, before.solanaAccount)
            XCTAssertEqual(after.ethereumChainId, before.ethereumChainId)
        }
    }

    private func grantAuthority(
        _ account: WalletAccountDescriptor, id: Int, profileIdentifier: UUID? = nil,
        host: String = "wallet.example", chainId: String = "0x1"
    ) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let fixture = try makeFixture(id: id, host: host)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        raw["authority"] = try authorityVersion(fixture.request.configurationKey, profileIdentifier: profileIdentifier).json
        raw["name"] = account.coin == .ethereum ? "requestAccounts" : "connect"
        raw["provider"] = account.coin == .ethereum ? "ethereum" : "solana"
        raw["body"] = account.coin == .ethereum ? ["address": "", "chainId": chainId] : ["publicKey": "", "object": [:]]
        let connection = try authorityFixture(raw)
        let handle = try accepted(await bridge.enqueue(ingress: connection.ingress, profileIdentifier: profileIdentifier)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let resolved = try await resolvedApprovalForTesting(
            snapshot: snapshot,
            action: .selectAccount(.init(coinType: account.coin, selectedAccounts: [], initiallyConnectedProviders: [], network: AuthorityTestNetworks.withChainIdHex(chainId))),
            decision: .accountSelection(.init(accounts: [account], ethereumNetwork: AuthorityTestNetworks.withChainIdHex(chainId))),
            accounts: [account.specificAccount], approvedAt: clock.date
        )
        guard case .authorized(let authorized) = await bridge.authorize(claim: claim, approval: resolved),
              authorized.consumeExecution(),
              let result = ApprovedCompletion.accountSelection(permit: authorized) else { throw Failure.expectedValue }
        let completion = await bridge.complete(permit: authorized, result: result)
        XCTAssertEqual(completion, .persisted)
        return (connection.request, handle)
    }

    private func admittedBroadcast(_ account: WalletAccountDescriptor, id: Int) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let fixture: Fixture
        if account.coin == .ethereum {
            fixture = try makeTransactionFixture(id: id)
        } else {
            let template = try makeFixture(id: id)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
            let publicKey = try XCTUnwrap(WalletCrypto.base58Decode(string: account.normalizedAddress))
            let message = Data([1, 0, 0, 1]) + publicKey + Data(repeating: 0, count: 32) + Data([0])
            raw["provider"] = "solana"
            raw["name"] = "signAndSendTransaction"
            raw["body"] = ["publicKey": account.normalizedAddress, "object": ["params": ["message": WalletCrypto.base58Encode(data: message)]]]
            fixture = try authorityFixture(raw)
        }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        return (fixture.request, handle)
    }

    private func admittedSigning(_ account: WalletAccountDescriptor, id: Int) async throws -> (request: SafariRequest, handle: RequestHandle) {
        let signing: Fixture
        if account.coin == .ethereum {
            signing = try makeFixture(id: id, name: "signPersonalMessage")
        } else {
            let fixture = try makeFixture(id: id)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
            raw["provider"] = "solana"
            raw["name"] = "signMessage"
            raw["body"] = ["publicKey": account.normalizedAddress, "object": ["params": ["message": "1111"]]]
            signing = try authorityFixture(raw)
        }
        let handle = try accepted(await bridge.enqueue(ingress: signing.ingress, profileIdentifier: nil)).handle
        guard case .found(let stored) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(stored.request?.authorizedAccount, account)
        return (signing.request, handle)
    }

    private func deliveredAuthority(_ handle: RequestHandle) async throws -> (response: [String: Any], state: [String: Any]) {
        guard case .found(let snapshot) = await bridge.load(handle: handle),
              case .response(let envelope) = await bridge.prepareResponseDelivery(id: handle.id,
                configurationKey: snapshot.configurationKey, requestToken: handle.requestToken, profileIdentifier: handle.profileIdentifier, access: .worker) else {
            throw Failure.expectedValue
        }
        return (try XCTUnwrap(envelope["response"] as? [String: Any]), try XCTUnwrap(envelope["state"] as? [String: Any]))
    }

    private func notSubmittedResponse(for request: SafariRequest) -> ResponseToExtension {
        ResponseToExtension(for: request, error: .init(messageKey: .failedToSend, code: ProviderResponseError.internalErrorCode))
            .markingApprovalCommitted()
    }

    func testObservationalReadsDoNotCreateFreshStorage() async throws {
        try FileManager.default.removeItem(at: rootURL)
        let handle = RequestHandle(id: 1, token: .init(value: UUID()), profileIdentifier: nil)
        let response = await bridge.responseStatus(handle: handle, configurationKey: "https://wallet.example", access: .worker)

        XCTAssertEqual(response, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.path))
    }

    func testObservationalReadsDoNotRecoverExpiredOrAbandonedRequests() async throws {
        let manual = try makeManualFixture(
            id: 950, enqueueAttempt: attempt(for: 950), latestConfigurations: []
        )
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let ordinary = try makeFixture(id: 951)
        let ordinaryHandle = try accepted(await bridge.enqueue(ingress: ordinary.ingress, profileIdentifier: nil)).handle
        guard case .claimed(let claim) = await bridge.claim(handle: ordinaryHandle) else {
            return XCTFail("Expected ordinary claim")
        }
        claim.releaseUnapproved()
        clock.setDate(manual.request.admissionDeadline.addingTimeInterval(1))
        let original = try Data(contentsOf: defaultProfileURL)
        let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted()
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized storage"); throw Failure.injectedWrite }
            }
        )
        let manualStatus = await observer.responseStatus(
            handle: manualHandle, configurationKey: manual.request.configurationKey, access: .worker
        )

        let ordinaryStatus = await observer.responseStatus(
            handle: ordinaryHandle, configurationKey: ordinary.request.configurationKey, access: .worker
        )
        XCTAssertEqual(manualStatus, .pending)
        XCTAssertEqual(ordinaryStatus, .pending)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted(), originalPaths)
    }

    func testAuthorityReconciliationDoesNotRecoverUnrelatedRequests() async throws {
        for interrupt in [false, true] {
            let id = interrupt ? 986 : 983
            let target = try makeFixture(id: id)
            let admission = try accepted(await bridge.enqueue(ingress: target.ingress, profileIdentifier: nil))
            let owner = storedRequestNativeOwner()
            if interrupt {
                let result = await bridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                )
                XCTAssertEqual(result, .persisted)
            }
            let expired = try makeFixture(id: id + 1, admissionDeadline: clock.date.addingTimeInterval(1))
            _ = try accepted(await bridge.enqueue(ingress: expired.ingress, profileIdentifier: nil))
            let abandoned = try makeFixture(id: id + 2)
            let abandonedHandle = try accepted(await bridge.enqueue(ingress: abandoned.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: abandonedHandle))
            claim.releaseUnapproved()
            clock.setDate(clock.date.addingTimeInterval(2))
            let recordsBefore = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
                .filter { ($0["id"] as? Int) == id + 1 || ($0["id"] as? Int) == id + 2 }
            XCTAssertEqual(recordsBefore.count, 2)

            if interrupt {
                let result = await bridge.interruptNativeApproval(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier
                )
                XCTAssertEqual(result, .interrupted)
            } else {
                let result = await bridge.completeImmediate(
                    handle: admission.handle, resolution: immediateResolution(for: target.request)
                )
                XCTAssertEqual(result, .persisted)
            }

            let recordsAfter = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
                .filter { ($0["id"] as? Int) == id + 1 || ($0["id"] as? Int) == id + 2 }
            XCTAssertEqual(recordsAfter as NSArray, recordsBefore as NSArray)
            XCTAssertTrue(FileManager.default.fileExists(atPath: operationLockURL(abandonedHandle).path))
        }
    }

    func testAuthorityReconciliationDoesNotRepairPermissionCorruption() async throws {
        for interrupt in [false, true] {
            let target = try makeFixture(id: interrupt ? 989 : 988)
            let admission = try accepted(await bridge.enqueue(ingress: target.ingress, profileIdentifier: nil))
            let owner = storedRequestNativeOwner()
            if interrupt {
                let result = await bridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                )
                XCTAssertEqual(result, .persisted)
            }
            try mutateStoredPermissions { $0[target.request.configurationKey] = "incompatible permissions" }
            let original = try Data(contentsOf: defaultProfileURL)
            let strict = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    io.replace = { _, _ in XCTFail("Authority reconciliation repaired storage"); throw Failure.injectedWrite }
                    io.synchronizePublishedFile = { _ in XCTFail("Authority reconciliation synchronized storage"); throw Failure.injectedWrite }
                })

            if interrupt {
                let result = await strict.interruptNativeApproval(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier
                )
                XCTAssertEqual(result, .retryablePersistenceFailure)
            } else {
                let result = await strict.completeImmediate(
                    handle: admission.handle, resolution: immediateResolution(for: target.request)
                )
                XCTAssertEqual(result, .retryablePersistenceFailure)
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        }
    }

    func testReadyStatusDoesNotSynchronizeOrAcknowledgeResponse() async throws {
        let fixture = try makeFixture(id: 952)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        let synchronizations = LockedTestValue(0)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in synchronizations.withValue { $0 += 1 }; throw Failure.injectedWrite }
            })
        let status = await observer.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)

        let wrongIdentity = await observer.responseStatus(handle: handle, configurationKey: "https://other.example", access: .worker)
        XCTAssertEqual(status, .ready)

        XCTAssertEqual(wrongIdentity, .missing)
        XCTAssertEqual(synchronizations.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        guard case .unavailable = await observer.prepareResponseDelivery(
            id: handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
        ) else { return XCTFail("Delivery must still require its durability barrier") }
        XCTAssertEqual(synchronizations.value, 1)
    }

    func testObservationalReadsRejectMissingAndUnsafeExistingStoreLocks() async throws {
        let fixture = try makeFixture(id: 953)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let lockURL = rootURL.appendingPathComponent("bridge-v9.lock")
        try FileManager.default.removeItem(at: lockURL)
        let missingLock = await bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(missingLock, .unavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
        try FileManager.default.createSymbolicLink(at: lockURL, withDestinationURL: defaultProfileURL)
        let original = try Data(contentsOf: defaultProfileURL)

        let unsafeStatus = await bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(unsafeStatus, .unavailable)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
    }

    func testObservationalReadsPreserveFutureDatesAndExpiredCompletedResponses() async throws {
        let fixture = try makeManualFixture(
            id: 958, enqueueAttempt: attempt(for: 958), latestConfigurations: []
        )
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let future = clock.date.addingTimeInterval(ExtensionBridge.responseExpiry)
        try mutateFirstStoredRecord { record in
            record["createdAt"] = future
            record["admissionCreatedAt"] = future
            record["approvalCutoff"] = future.addingTimeInterval(ExtensionBridge.requestTTL)
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var completed = try XCTUnwrap(state["completed"] as? [String: Any])
            completed["since"] = future
            state["completed"] = completed
            record["state"] = state
        }
        let original = try Data(contentsOf: defaultProfileURL)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized storage"); throw Failure.injectedWrite }
            }
        )
        for observedAt in [clock.date, future.addingTimeInterval(ExtensionBridge.responseExpiry + 1)] {
            clock.setDate(observedAt)
            let status = await observer.responseStatus(
                handle: handle, configurationKey: fixture.request.configurationKey, access: .worker
            )
            XCTAssertEqual(status, .ready)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        }
        await bridge.performMaintenance(profileIdentifier: nil)
        let retired = await observer.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(retired, .missing)
    }

    @MainActor
    func testObservationalReadsDoNotRecoverOrSynchronizeBroadcastCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 959)
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        execution.permit.releaseLease()

        let original = try Data(contentsOf: defaultProfileURL)
        let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted()
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation recovered checkpoint"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized checkpoint"); throw Failure.injectedWrite }
            }
        )
        let response = await observer.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )

        XCTAssertEqual(response, .pending)

        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted(), originalPaths)
        await bridge.performMaintenance(profileIdentifier: nil)
        let recovered = await observer.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )
        XCTAssertEqual(recovered, .ready)
    }

    func testScopedMaintenanceRecoversOnlyItsProfile() async throws {
        let fixture = try makeFixture(id: 954)
        let profile = UUID()
        let first = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let second = try accepted(await bridge.enqueue(ingress: try profileFixture(fixture, profileIdentifier: profile).ingress, profileIdentifier: profile)).handle
        clock.setDate(fixture.request.admissionDeadline)
        let otherData = try Data(contentsOf: profileURL(profile))
        await bridge.performMaintenance(profileIdentifier: nil)
        let firstStatus = await bridge.responseStatus(handle: first, configurationKey: fixture.request.configurationKey, access: .worker)
        let secondStatus = await bridge.responseStatus(handle: second, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(firstStatus, .ready)
        XCTAssertEqual(secondStatus, .pending)
        XCTAssertEqual(try Data(contentsOf: profileURL(profile)), otherData)
    }

#if os(macOS)
    func testObservationalReadsFailPromptlyUnderStoreLockContention() async throws {
        let fixture = try makeFixture(id: 955)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let original = try Data(contentsOf: defaultProfileURL)
        try await CrossProcessLockTestFixture.withHeldLock(
            at: rootURL.appendingPathComponent("bridge-v9.lock"),
            readyURL: rootURL.appendingPathComponent("observation-holder-ready")
        ) {
            let started = ContinuousClock.now
            let response = await self.bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)

            XCTAssertEqual(response, .unavailable)
            XCTAssertLessThan(started.duration(to: .now), .milliseconds(500))
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
    }
#endif

    func testWorkflowPolicyIsV4AndPrivateBrowsingRemainsUnsupported() async throws {
        XCTAssertEqual(ExtensionBridge.workflowVersion, 4)
        XCTAssertEqual(ExtensionBridge.maximumRequests, 8)
        XCTAssertEqual(ExtensionBridge.maximumRequestsPerHost, 4)
        XCTAssertEqual(ExtensionBridge.maximumRetainedRequests, 16)
        XCTAssertEqual(ExtensionBridge.maximumRetainedRequestsPerOrigin, 12)
        XCTAssertEqual(ExtensionBridge.requestTTL, 15 * 60)
        XCTAssertEqual(ExtensionBridge.responseExpiry, 60 * 60)

        let fixture = try makeFixture(id: 1)
        guard case .rejected = await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil,
            privateBrowsing: true
        ) else { return XCTFail("Expected private browsing rejection") }
    }

    func testProviderRevisionsDecodingAndEncodingPreserveWireShape() throws {
        let validValues: [[String: Any]] = [
            ["ethereum": 0, "solana": 9_007_199_254_740_991],
            ["ethereum": 9_007_199_254_740_991, "solana": 0],
            ["ethereum": NSNumber(value: 1.0), "solana": NSNumber(value: 2.0)],
        ]
        for rawValue in validValues {
            let expected = try XCTUnwrap(ProviderRevisions(rawValue: rawValue))
            let jsonData = try JSONSerialization.data(withJSONObject: rawValue)
            let decodedJSON = try JSONDecoder().decode(
                ProviderRevisions.self,
                from: jsonData
            )
            XCTAssertEqual(decodedJSON, expected)
            let encodedJSON = try JSONEncoder().encode(decodedJSON)
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: encodedJSON) as? NSDictionary,
                expected.json as NSDictionary
            )

            let plistData = try PropertyListSerialization.data(
                fromPropertyList: rawValue,
                format: .binary,
                options: 0
            )
            let decodedPlist = try PropertyListDecoder().decode(
                ProviderRevisions.self,
                from: plistData
            )
            XCTAssertEqual(decodedPlist, expected)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            XCTAssertEqual(
                try PropertyListSerialization.propertyList(
                    from: encoder.encode(decodedPlist), options: [], format: nil
                ) as? NSDictionary,
                expected.json as NSDictionary
            )
        }
    }

    func testProviderRevisionsDecodingRejectsInvalidWireValues() throws {
        for rawValue in invalidProviderRevisionValues {
            let message = String(describing: rawValue)
            XCTAssertNil(ProviderRevisions(rawValue: rawValue), message)
            let jsonData = try JSONSerialization.data(
                withJSONObject: rawValue,
                options: [.fragmentsAllowed]
            )
            XCTAssertThrowsError(try JSONDecoder().decode(
                ProviderRevisions.self,
                from: jsonData
            ), message)
            if PropertyListSerialization.propertyList(rawValue, isValidFor: .binary) {
                let plistData = try PropertyListSerialization.data(
                    fromPropertyList: rawValue, format: .binary, options: 0
                )
                XCTAssertThrowsError(try PropertyListDecoder().decode(
                    ProviderRevisions.self,
                    from: plistData
                ), message)
            }
        }
    }

    func testInternalRequestsRejectWorkerExecutionAuthority() throws {
        let execution: [String: Any] = [
            "id": 1, "workflowVersion": ExtensionBridge.workflowVersion,
            "subject": "executeNativeApproval", "requestToken": UUID().uuidString.lowercased(),
            "configurationKey": "https://wallet.example",
            "executionDeadline": 1_700_000_160_000,
            "claimID": UUID().uuidString.lowercased(), "revisions": ["ethereum": 0, "solana": 0],
        ]
        XCTAssertThrowsError(try JSONDecoder().decode(InternalSafariRequest.self,
            from: JSONSerialization.data(withJSONObject: execution)))
    }

    private var invalidProviderRevisionValues: [Any] {
        var values: [Any] = [
            [:] as [String: Any],
            ["ethereum": 0],
            ["solana": 0],
            ["ethereum": 0, "solana": 0, "extra": 0],
            "invalid",
            [0, 0],
            NSNull(),
        ]
        for key in ["ethereum", "solana"] {
            for invalid: Any in [-1, 9_007_199_254_740_992, true, false, 1.5, "1", NSNull()] {
                var value: [String: Any] = ["ethereum": 0, "solana": 0]
                value[key] = invalid
                values.append(value)
            }
        }
        return values
    }

    func testCompletionReadFailureIsRetryableWithoutLosingOwnership() async throws {
        let fixture = try makeFixture(id: 742)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let unavailable = LockedTestValue(true)
        let writer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
            if unavailable.value { return .unavailable }
            return baseIO.readSnapshot(url, maximumBytes)
        }
            })

        let failed = await writer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(failed, .retryablePersistenceFailure)
        unavailable.value = false
        let retried = await writer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(retried, .persisted)
    }


    func testStoreLeavesUnrelatedFilesAndDirectoriesUntouched() async throws {
        var preservedFiles = [URL: Data]()
        for name in ["other-profiles", "other-locks"] {
            let directory = rootURL.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let url = directory.appendingPathComponent("unrelated.state")
            let data = Data("preserve unrelated state".utf8)
            try data.write(to: url)
            preservedFiles[url] = data
        }
        let unrelatedURL = rootURL.appendingPathComponent("unrelated.data")
        let unrelated = Data("preserve unrelated data".utf8)
        try unrelated.write(to: unrelatedURL)
        preservedFiles[unrelatedURL] = unrelated

        guard case .available(let initial) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected empty store") }
        XCTAssertTrue(initial.isEmpty)

        _ = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 81).ingress,
            profileIdentifier: nil
        ))
        let profile = try storedProfile()
        XCTAssertEqual(profile["schemaVersion"] as? Int, 9)
        _ = await bridge.list(profileIdentifier: nil)
        for (url, data) in preservedFiles {
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultProfileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL
            .appendingPathComponent("operation-locks-v9", isDirectory: true)
            .path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL
            .appendingPathComponent("bridge-v9.lock").path))
    }

    func testMaintenanceRemovesOrphanedWritesAndPreservesUnrelatedEntries() async throws {
        let profileDirectory = defaultProfileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        let temporaryName = ".profile-write-\(UUID().uuidString.lowercased()).tmp"
        var preservedFiles = [URL: Data]()
        var preservedLinks = [URL]()
        for directory in [rootURL!, profileDirectory] {
            for name in ["unrelated.state", ".profile-write-invalid.tmp", temporaryName + ".extra"] {
                let url = directory.appendingPathComponent(name)
                let data = Data("preserve".utf8)
                try data.write(to: url)
                preservedFiles[url] = data
            }
            let link = directory.appendingPathComponent(temporaryName)
            let target = directory.appendingPathComponent("unrelated.state")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            preservedLinks.append(link)
            let nested = directory.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let child = nested.appendingPathComponent(temporaryName)
            let data = Data("preserve nested file".utf8)
            try data.write(to: child)
            preservedFiles[child] = data
        }

        for allProfiles in [true, false] {
            let orphans = [rootURL!, profileDirectory].map {
                $0.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
            }
            for url in orphans { try Data("interrupted snapshot".utf8).write(to: url) }
            if allProfiles {
                await bridge.performMaintenance()
            } else {
                await bridge.performMaintenance(profileIdentifier: nil)
            }
            for url in orphans { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
            for (url, data) in preservedFiles { XCTAssertEqual(try Data(contentsOf: url), data) }
            for url in preservedLinks {
                XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
            }
        }
    }

    func testOrdinaryStoreAccessLeavesOrphanedWritesForMaintenance() async throws {
        let fixture = try makeFixture(id: 82)
        let orphans = [rootURL!, defaultProfileURL.deletingLastPathComponent()].map {
            $0.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        }
        for url in orphans { try Data("interrupted snapshot".utf8).write(to: url) }

        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        guard case .snapshot = await bridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ), case .available = await bridge.list(profileIdentifier: nil),
           case .found = await bridge.load(handle: handle) else {
            return XCTFail("Expected available store")
        }
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        defer { claim.releaseUnapproved() }
        for url in orphans { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }

        await bridge.performMaintenance(profileIdentifier: nil)
        for url in orphans { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testFullMaintenanceRemovesRootOrphansWithoutProfiles() async throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try Data("interrupted snapshot".utf8).write(to: orphan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))

        await bridge.performMaintenance()

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))
    }

    func testFullMaintenanceAttemptsOrphanCleanupOnceAcrossProfiles() throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        let removalAttempts = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.removeItem = { url in
                    if url.resolvingSymlinksInPath().path == orphan.resolvingSymlinksInPath().path {
                        removalAttempts.withValue { $0 += 1 }
                        throw Failure.injectedWrite
                    }
                    try FileManager.default.removeItem(at: url)
                }
            }
        ))
        let identifiers: [UUID?] = [nil, UUID(), UUID()]
        for identifier in identifiers {
            guard case .snapshot = store.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: identifier
            ) else { return XCTFail("Expected initialized profile") }
        }
        try Data("interrupted snapshot".utf8).write(to: orphan)

        store.performMaintenance()

        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testOrphanedWriteCleanupFailureDoesNotBlockRecoveryAndRetriesAtNextMaintenance() throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try Data("interrupted snapshot".utf8).write(to: orphan)
        let failRemoval = LockedTestValue(true)
        let removalAttempts = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.removeItem = { url in
                    if url.resolvingSymlinksInPath().path == orphan.resolvingSymlinksInPath().path {
                        removalAttempts.withValue { $0 += 1 }
                        if failRemoval.value { throw Failure.injectedWrite }
                    }
                    try FileManager.default.removeItem(at: url)
                }
            }
        ))
        store.performMaintenance(profileIdentifier: nil)
        guard case .available = store.list(profileIdentifier: nil) else {
            return XCTFail("Cleanup failure must not block recovery")
        }
        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        failRemoval.value = false
        guard case .available = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected available store")
        }
        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        store.performMaintenance()
        XCTAssertEqual(removalAttempts.value, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testStoreExcludesBridgeRootFromBackup() async throws {
        var mutableRootURL = try XCTUnwrap(rootURL)
        var includedValues = URLResourceValues()
        includedValues.isExcludedFromBackup = false
        try mutableRootURL.setResourceValues(includedValues)
        XCTAssertEqual(
            try rootURL.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            ).isExcludedFromBackup,
            false
        )

        _ = await bridge.list(profileIdentifier: nil)

        let values = try rootURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testStoreRecreatesRootAndExcludesItFromBackupOnNextAccess() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        try FileManager.default.removeItem(at: rootURL)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected recreated store")
        }

        let recreatedRoot = URL(fileURLWithPath: rootURL.path, isDirectory: true)
        XCTAssertEqual(
            try recreatedRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: recreatedRoot.appendingPathComponent("bridge-v9.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))
    }

    @MainActor
    func testActivePayloadAndResponsesSurviveEveryPersistedState()
        async throws {
        let fixture = try makeTransactionFixture(id: 85)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(
            try Data(contentsOf: defaultProfileURL).prefix(8),
            Data("bplist00".utf8)
        )
        XCTAssertEqual(
            try firstStoredBody("pending"),
            try bodyData(for: fixture.ingress)
        )
        let payload = try XCTUnwrap(firstStoredState("pending")["request"] as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["name", "provider", "admissionDeadlineMilliseconds", "bodyData"])
        XCTAssertEqual(payload["admissionDeadlineMilliseconds"] as? Int, fixture.request.admissionDeadlineMilliseconds)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let pending) = await bridge.load(handle: handle) else {
            return XCTFail("Expected pending request after restart")
        }
        XCTAssertEqual(pending.phase, .queued)

        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertEqual(
            try firstStoredBody("claimed"),
            try bodyData(for: fixture.ingress)
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let claimed) = await bridge.load(handle: handle) else {
            return XCTFail("Expected held claim after restart")
        }
        XCTAssertEqual(claimed.phase, .approving)
        XCTAssertNil(claimed.nativeApproval)
        XCTAssertNil(claimed.nativeExecutionContext)

        let permit = try await reviewedExecution(claim)
        let recovery = permit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try firstStoredState("broadcastPrepared")
        XCTAssertEqual(try firstStoredBody("broadcastPrepared"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(
            broadcast["recoveryResponse"] as? Data,
            ExtensionBridge.payloadData(recovery.json(messages: .testingEnglish), options: [.sortedKeys])
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let prepared) = await bridge.load(handle: handle) else {
            return XCTFail("Expected held broadcast after restart")
        }
        XCTAssertEqual(prepared.phase, .approving)

        let response = permit.response
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let completed = try firstStoredState("completed")
        XCTAssertEqual(Set(completed.keys), ["since", "response", "acknowledged"])
        XCTAssertEqual(completed["acknowledged"] as? Bool, false)
        XCTAssertEqual(
            completed["response"] as? Data,
            ExtensionBridge.payloadData(response.json(messages: .testingEnglish), options: [.sortedKeys])
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let terminal) = await bridge.load(handle: handle) else {
            return XCTFail("Expected completed response after restart")
        }
        XCTAssertEqual(terminal.phase, .responded)
        XCTAssertNil(terminal.request)
        XCTAssertNil(terminal.nativeApproval)
        XCTAssertNil(terminal.nativeDeliveryReceipt)
        XCTAssertNil(terminal.nativeExecutionContext)
    }

    func testStoredBodyPreservesJSONTypesUnknownFieldsAndRetryFingerprint() async throws {
        let template = try makeFixture(id: 86)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        let deadline = template.request.admissionDeadlineMilliseconds - 1
        raw["admissionDeadline"] = deadline
        var body = try XCTUnwrap(raw["body"] as? [String: Any])
        var object = try XCTUnwrap(body["object"] as? [String: Any])
        object["extensionData"] = [
            "flag": true,
            "number": 1,
            "fraction": 1.25,
            "largeInteger": 9_007_199_254_740_991,
            "values": [true, 1, NSNull()],
        ] as [String: Any]
        body["object"] = object
        raw["body"] = body
        let fixture = try authorityFixture(raw)
        let admitted = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let snapshot) = await bridge.load(handle: admitted.handle) else {
            return XCTFail("Expected JSON body after restart")
        }
        let request = try XCTUnwrap(snapshot.request)
        XCTAssertEqual(request.admissionDeadlineMilliseconds, deadline)
        XCTAssertEqual(try firstStoredBody("pending"), try bodyData(for: fixture.ingress))
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, admitted.handle)
        XCTAssertEqual(replay.admissionKind, .replay)

        var extensionData = try XCTUnwrap(object["extensionData"] as? [String: Any])
        extensionData["flag"] = 1
        object["extensionData"] = extensionData
        body["object"] = object
        raw["body"] = body
        let changed = try authorityFixture(raw)
        guard case .rejected = await bridge.enqueue(ingress: changed.ingress, profileIdentifier: nil) else {
            return XCTFail("A boolean changed to a number must conflict with the original attempt")
        }
    }

    @MainActor
    func testStoredPayloadPreservesDeferredMalformedBodyErrors() async throws {
        let account = WalletAccountDescriptor(
            walletID: "stored-solana-wallet", coin: .solana,
            normalizedAddress: "11111111111111111111111111111111", derivationPath: "m/44'/501'/0'/0'"
        )
        _ = try await grantAuthority(account, id: 90)
        let template = try makeFixture(id: 87)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        for (index, provider) in ["ethereum", "solana"].enumerated() {
            var raw = original
            raw["id"] = 87 + index
            raw["enqueueAttempt"] = attempt(for: 87 + index)
            raw["provider"] = provider
            raw["name"] = provider == "ethereum" ? "ecRecover" : "signAllTransactions"
            raw["body"] = provider == "ethereum"
                ? ["address": "", "object": NSNull()]
                : ["publicKey": account.normalizedAddress, "object": ["params": ["messages": NSNull()]]]
            let fixture = try authorityFixture(raw)
            let admitted = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            guard case .found(let originalSnapshot) = await bridge.load(handle: admitted.handle),
                  let originalBinding = originalSnapshot.requestBinding,
                  case .immediate(let expected) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: originalBinding, catalog: nil) else {
                return XCTFail("Expected the existing deferred provider error")
            }
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let snapshot) = await bridge.load(handle: admitted.handle),
                  let binding = snapshot.requestBinding,
                  case .immediate(let actual) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: binding, catalog: nil) else {
                return XCTFail("Expected the deferred provider error after restart")
            }
            XCTAssertEqual(actual.response(for: binding.request)?.json(messages: .testingEnglish) as NSDictionary?, expected.response(for: originalBinding.request)?.json(messages: .testingEnglish) as NSDictionary?)
        }
    }

    func testStoredPayloadEnvelopeLimitIncludesRequestMetadata() async throws {
        let fixture = try makeFixture(id: 89, message: "")
        _ = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        var body = try XCTUnwrap(raw["body"] as? [String: Any])
        let bodyOverhead = try bodyData(for: fixture.ingress).count
        body["object"] = ["data": String(repeating: "x", count: ExtensionBridge.maximumPayloadBytes - bodyOverhead)]
        let oversizedBodyData = try XCTUnwrap(ExtensionBridge.payloadData(body, options: [.sortedKeys]))
        XCTAssertEqual(oversizedBodyData.count, ExtensionBridge.maximumPayloadBytes)
        raw["body"] = body
        XCTAssertTrue(WireProtocol.validate(.dappRequest, value: raw))
        XCTAssertGreaterThan(
            try XCTUnwrap(ExtensionBridge.payloadData(raw, options: [.sortedKeys])).count,
            ExtensionBridge.maximumPayloadBytes
        )
        let fingerprint = try XCTUnwrap(ExtensionBridge.correlationFingerprint(raw))
        try mutateFirstStoredRecord { record in
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var pending = try XCTUnwrap(state["pending"] as? [String: Any])
            var request = try XCTUnwrap(pending["request"] as? [String: Any])
            request["bodyData"] = oversizedBodyData
            pending["request"] = request
            state["pending"] = pending
            record["state"] = state
            record["requestFingerprint"] = fingerprint
        }
        try await assertStoredProfileUnavailableAndUnchanged()
    }

    func testStoredPayloadMaterializesSnapshotsAndRecoveryDiscovery() throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let ordinary = try makeFixture(id: 901)
        let manual = try makeManualFixture(
            id: 902,
            enqueueAttempt: attempt(for: 902),
            latestConfigurations: []
        )
        let ordinaryHandle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: ordinary.ingress,
            profileIdentifier: nil
        )).handle
        let manualHandle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: manual.ingress,
            profileIdentifier: nil
        )).handle

        guard case .available(let snapshots) = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected validated snapshots")
        }
        XCTAssertEqual(snapshots[ordinaryHandle]?.request?.id, ordinary.request.id)
        XCTAssertEqual(snapshots[manualHandle]?.request?.id, manual.request.id)

        guard case .found(let ordinarySnapshot) = store.load(handle: ordinaryHandle) else {
            return XCTFail("Expected ordinary snapshot")
        }
        XCTAssertEqual(ordinarySnapshot.request?.id, ordinary.request.id)

        let page = try recoveryRequests(store.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Set(page.map(\.handle)), [ordinaryHandle, manualHandle])
        XCTAssertEqual(page.filter(\.manual).map(\.handle), [manualHandle])
        guard case .found(let manualSnapshot) = store.load(handle: manualHandle) else {
            return XCTFail("Expected manual switch snapshot")
        }
        XCTAssertEqual(manualSnapshot.request?.id, manual.request.id)

        let coalescing = try makeManualFixture(
            id: 903,
            enqueueAttempt: attempt(for: 903),
            latestConfigurations: []
        )
        let admission = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: coalescing.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(admission.handle, manualHandle)
        XCTAssertEqual(admission.admissionKind, .coalesced)
    }

    func testStoredPayloadObservesChangesFromAnotherStore() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let otherStore = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let first = try makeFixture(id: 904)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: first.ingress,
            profileIdentifier: nil
        )).handle
        guard case .found = store.load(handle: handle) else {
            return XCTFail("Expected initial request")
        }
        guard case .found = store.load(handle: handle) else {
            return XCTFail("Expected a fresh read of the same request")
        }

        let second = try makeFixture(id: 905)
        _ = try accepted(otherStore.enqueueWithoutNetworkLookupForTesting(ingress: second.ingress, profileIdentifier: nil))
        let completion = await ExtensionBridge(store: otherStore).completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: first.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .found(let completed) = store.load(handle: handle) else {
            return XCTFail("Expected the other store's completion")
        }
        XCTAssertEqual(completed.phase, .responded)
        XCTAssertNil(completed.request)

        let persisted = try Data(contentsOf: defaultProfileURL)
        try Data("corrupt profile".utf8).write(to: defaultProfileURL)
        guard case .unavailable = store.load(handle: handle) else {
            return XCTFail("Expected corruption to be observed on the next operation")
        }
        try persisted.write(to: defaultProfileURL)
        guard case .found = store.load(handle: handle) else {
            return XCTFail("Expected a fresh read after the profile is restored")
        }
        try FileManager.default.removeItem(at: defaultProfileURL)
        guard case .missing = store.load(handle: handle) else {
            return XCTFail("Expected removal to be observed on the next operation")
        }
    }

    func testCachedProfileStillChecksExpectedProfileIdentity() throws {
        let profileIdentifier = UUID()
        let profile = ExtensionRequestProfile.State(
            profileIdentifier: profileIdentifier, authorityEpoch: UUID(),
            revocationCursor: .init(epoch: UUID(), sequence: 0)
        )
        let data = try ExtensionRequestProfileCodec.encode(profile)
        var codec = ExtensionRequestProfileCodec()
        for expectedIdentifier in [profileIdentifier, profileIdentifier, nil, UUID(), profileIdentifier] {
            let decoded = codec.decodeProfile(
                data, expectedIdentifier: expectedIdentifier, recoverAuthority: true
            )
            XCTAssertEqual(decoded != nil, expectedIdentifier == profileIdentifier)
        }
    }

    @MainActor
    func testCachedProfileStillExpiresRequestsAndRecoversReleasedBroadcasts() async throws {
        let pending = try makeFixture(id: 906)
        let pendingHandle = try accepted(await bridge.enqueue(ingress: pending.ingress, profileIdentifier: nil)).handle
        let execution = try await makeExecutableNativePermit(id: 907)
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        let warmStatus = await bridge.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )
        XCTAssertEqual(warmStatus, .pending)
        let original = try Data(contentsOf: defaultProfileURL)

        clock.setDate(pending.request.admissionDeadline.addingTimeInterval(1))
        execution.permit.releaseLease()
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        await bridge.performMaintenance(profileIdentifier: nil)

        let expired = try await deliveredAuthority(pendingHandle)
        XCTAssertEqual((expired.response["error"] as? [String: Any])?["code"] as? Int, 4001)
        let recovered = try await deliveredAuthority(execution.handle)
        XCTAssertTrue(NSDictionary(dictionary: recovered.response).isEqual(to: execution.permit.recoveryResponse.json(messages: .testingEnglish)))
    }

    @MainActor
    func testCanonicalBodySurvivesClaimReleaseRollbackAndBroadcast() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let fixture = try makeTransactionFixture(id: 906)
        let rawObject = try JSONSerialization.jsonObject(with: fixture.ingress.canonicalData)
        let originalData = try JSONSerialization.data(
            withJSONObject: rawObject,
            options: [.prettyPrinted, .sortedKeys]
        )
        XCTAssertNotEqual(originalData, fixture.ingress.canonicalData)
        let ingress = ExtensionBridge.Ingress(
            request: fixture.request,
            canonicalData: originalData,
            fingerprint: fixture.ingress.fingerprint,
            authority: fixture.ingress.authority,
            replayOnly: false,
            responseOwner: fixture.ingress.responseOwner,
            approvalWindow: fixture.ingress.approvalWindow
        )
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil)).handle
        let initialClaim = try approvalClaim(store.claim(handle: handle))
        XCTAssertEqual(try firstStoredBody("claimed"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(store.abandon(claim: initialClaim), .persisted)
        XCTAssertEqual(try firstStoredBody("pending"), try bodyData(for: fixture.ingress))

        let rollbackClaim = try approvalClaim(store.claim(handle: handle))
        XCTAssertTrue(rollbackClaim.adoptForExecution())
        XCTAssertEqual(store.abandon(claim: rollbackClaim), .persisted)
        XCTAssertEqual(try firstStoredBody("pending"), try bodyData(for: fixture.ingress))

        let claim = try approvalClaim(store.claim(handle: handle))
        let permit = try await reviewedExecution(claim)
        _ = permit.recoveryResponse
        XCTAssertEqual(prepareReviewedBroadcast(permit, in: store), .persisted)
        XCTAssertEqual(try firstStoredBody("broadcastPrepared"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(completeReviewedExecution(permit, in: store), .persisted)
        guard case .found(let completed) = store.load(handle: handle) else {
            return XCTFail("Expected completed snapshot")
        }
        XCTAssertNil(completed.request)
    }

    @MainActor
    func testStoredPayloadSupportsExpiryAndAbandonedExecutionRecovery() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        for (index, state) in ["pending", "claimed", "broadcastPrepared"].enumerated() {
            let fixture = try makeTransactionFixture(id: 907 + index)
            let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            var expectedRecovery: ResponseToExtension?
            if state != "pending" {
                let claim = try approvalClaim(store.claim(handle: handle))
                if state == "broadcastPrepared" {
                    let permit = try await reviewedExecution(claim)
                    expectedRecovery = permit.recoveryResponse
                    XCTAssertEqual(prepareReviewedBroadcast(permit, in: store), .persisted)
                    permit.releaseLease()
                } else {
                    claim.releaseUnapproved()
                }
            }
            clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
            guard case .found(let recovered) = store.load(handle: handle) else {
                return XCTFail("Expected recovery from \(state)")
            }
            XCTAssertEqual(recovered.phase, .responded)
            XCTAssertNil(recovered.request)
            let terminal = try responseJSON(store.prepareResponseDelivery(
                handle: handle,
                configurationKey: fixture.request.configurationKey, access: .worker
            ))
            let expected = expectedRecovery ?? ResponseToExtension(for: fixture.request, payload: .error(.userRejected))
            XCTAssertEqual(terminal as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        }
    }

    func testStoredPayloadSurvivesFailedAndAmbiguousWrites() async throws {
        let failBeforeWrite = LockedTestValue(false)
        let failAfterWrite = LockedTestValue(false)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.replace = { data, url in
                if failBeforeWrite.value { throw Failure.injectedWrite }
                try baseIO.replace(data, url)
                if failAfterWrite.value { throw Failure.injectedWrite }
            }
            }
        ))
        let fixture = try makeFixture(id: 910)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        failBeforeWrite.value = true
        XCTAssertEqual(store.reject(handle: handle), .retryablePersistenceFailure)
        failBeforeWrite.value = false
        guard case .found(let pending) = store.load(handle: handle) else {
            return XCTFail("Expected the persisted pending request after a failed write")
        }
        XCTAssertEqual(pending.phase, .queued)
        XCTAssertEqual(pending.request?.id, fixture.request.id)

        failAfterWrite.value = true
        let completion = await ExtensionBridge(store: store).completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        failAfterWrite.value = false
        guard case .found(let completed) = store.load(handle: handle) else {
            return XCTFail("Expected completion after exact read-back recovery")
        }
        XCTAssertNil(completed.request)
    }

    func testLostEnqueueReplyDeduplicatesTheExactAttempt() async throws {
        final class WriteControl: Sendable {
            let baseIO: ExtensionRequestStoreFiles.IO
            init(baseIO: ExtensionRequestStoreFiles.IO) { self.baseIO = baseIO }
            let shouldThrow = LockedTestValue(true)
            func write(_ data: Data, to url: URL) throws {
                try baseIO.replace(data, url)
                let fail = url.pathExtension == "state" && shouldThrow.withValue { value in
                    defer { value = false }
                    return value
                }
                if fail { throw Failure.injectedWrite }
            }
        }
        let writes = WriteControl(baseIO: .live(directoryBoundary: rootURL))
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { try writes.write($0, to: $1) }
            }
        )
        let fixture = try makeFixture(id: 2)

        let first = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let retry = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let repeated = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(first.admissionKind, .new)
        XCTAssertEqual(retry.handle, repeated.handle)
        XCTAssertEqual(first.handle, retry.handle)
        XCTAssertEqual(
            first.nativeDeliveryNonce,
            retry.nativeDeliveryNonce
        )
        XCTAssertEqual(
            retry.nativeDeliveryNonce,
            repeated.nativeDeliveryNonce
        )
        XCTAssertEqual(retry.admissionKind, .replay)
        XCTAssertEqual(repeated.admissionKind, .replay)
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected list") }
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(
            snapshots[first.handle]?.nativeDeliveryNonce,
            first.nativeDeliveryNonce
        )
    }

    @MainActor
    func testAdmissionRetryAfterPreAdmissionRollbackCannotRepeatASubmittedTransfer() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_451)
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let claim = try approvalClaim(await bridge.claim(handle: admission.handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)

        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let outage = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in url == indexURL ? .unavailable : read(url, limit) }
        })
        var replayOnly = raw
        replayOnly["replayOnly"] = true
        let replay = try authorityFixture(replayOnly)
        for retry in [fixture.ingress, replay.ingress] {
            guard case .unavailable = await outage.enqueue(ingress: retry, profileIdentifier: nil) else {
                return XCTFail("The missing admission must wait for readable nonce evidence")
            }
        }

        uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-1))
        bridge = makeNonceReservationBridge(uptime: uptime)
        await bridge.performMaintenance()
        guard case .authorized(let independentPermit) = try await authorizeAutomaticNonce("0x0", id: 77_454) else {
            return XCTFail("Another request may reuse the nonce after its protection window")
        }
        independentPermit.releaseLease()
        let otherDocument = NativeRequestContext.ResponseOwner.document(.init(tabID: 2, frameID: 0, documentID: nil,
            documentSession: attempt(for: 77_452)))
        for retry in [fixture.ingress, replay.ingress] {
            guard case .submissionUnknown = await bridge.enqueue(ingress: retry, profileIdentifier: nil) else {
                return XCTFail("The original document must learn its transfer may have been submitted")
            }
        }
        guard case .accepted(let foreign) = ExtensionBridge.dappIngressResult(request: fixture.request, rawObject: raw, responseOwner: otherDocument),
              case .rejected = await bridge.enqueue(ingress: foreign, profileIdentifier: nil) else {
            return XCTFail("A foreign document must not recover the admission")
        }
        var mismatched = raw
        mismatched["id"] = 77_455
        guard case .rejected = await bridge.enqueue(ingress: try authorityFixture(mismatched).ingress, profileIdentifier: nil) else {
            return XCTFail("An attempt token must not recover a different payload")
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), beforeAdmission)

        let otherProfile = UUID()
        let independent = try profileFixture(fixture, profileIdentifier: otherProfile)
        XCTAssertEqual(independent.ingress.fingerprint, fixture.ingress.fingerprint)
        let otherAdmission = try accepted(await bridge.enqueue(ingress: independent.ingress, profileIdentifier: otherProfile))
        XCTAssertEqual(otherAdmission.admissionKind, .new)

        var freshRequest = raw
        freshRequest["enqueueAttempt"] = attempt(for: 77_453)
        let fresh = try authorityFixture(freshRequest)
        let freshAdmission = try accepted(await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil))
        XCTAssertEqual(freshAdmission.admissionKind, .new)
    }

    @MainActor
    func testRolledBackHandlesShareOneEthereumAttemptButCannotReadEachOthersResults() async throws {
        let fixture = try makeTransactionFixture(id: 78_820)
        guard case .document(let firstDocument) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        func delivery(_ handle: RequestHandle, to document: NativeRequestContext.DocumentIdentity) async -> ExtensionBridge.ResponseReadResult {
            await bridge.prepareResponseDelivery(id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .document(document))
        }
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let first = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let firstPending = try Data(contentsOf: defaultProfileURL)
        let firstClaim = try approvalClaim(await bridge.claim(handle: first))
        let firstExecution = try await reviewedExecution(firstClaim, automaticNonce: "0x0")

        let document = NativeRequestContext.DocumentIdentity(tabID: 2, frameID: 0, documentID: nil, documentSession: attempt(for: 78_821))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        guard case .accepted(let retry) = ExtensionBridge.dappIngressResult(request: fixture.request, rawObject: raw, responseOwner: .document(document))
        else { throw Failure.expectedValue }
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        guard case .unavailable = await bridge.enqueue(ingress: retry, profileIdentifier: nil) else {
            return XCTFail("A live reservation already owns this attempt")
        }
        let poller = pollerForMissingTransfer(bridge)
        let key = fixture.request.configurationKey
        guard case .pending = await poller.poll(handle: first, configurationKey: key, maintenance: .none, access: .document(firstDocument))
        else { return XCTFail("Polling must wait for the live owner") }
        firstExecution.releaseLease()
        guard case .missing = await poller.poll(handle: first, configurationKey: key, maintenance: .interactive, access: .document(firstDocument))
        else { return XCTFail("An abandoned reservation has no broadcast outcome") }
        var changedRequest = raw
        changedRequest["id"] = 78_822
        let changed = try authorityFixture(changedRequest)
        guard case .rejected = await bridge.enqueue(ingress: changed.ingress, profileIdentifier: nil) else {
            return XCTFail("An attempt token cannot be reused for different request bytes after rollback")
        }
        let second = try accepted(await bridge.enqueue(ingress: retry, profileIdentifier: nil)).handle
        XCTAssertNotEqual(second, first)
        let secondClaim = try approvalClaim(await bridge.claim(handle: second))
        let secondExecution = try await reviewedExecution(secondClaim, automaticNonce: "0x1")
        let secondClaimed = try Data(contentsOf: defaultProfileURL)
        try firstPending.write(to: defaultProfileURL, options: .atomic)
        guard case .unavailable = await bridge.claim(handle: first) else {
            return XCTFail("Restoring the first profile must not let both handles proceed")
        }

        try secondClaimed.write(to: defaultProfileURL, options: .atomic)
        let checkpoint = await prepareReviewedBroadcast(secondExecution)
        XCTAssertEqual(checkpoint, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(secondExecution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(secondExecution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)
        let completion = await completeReviewedExecution(secondExecution, result: result)
        XCTAssertEqual(completion, .persisted)
        let terminal = try Data(contentsOf: defaultProfileURL)
        try firstPending.write(to: defaultProfileURL, options: .atomic)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, first)
        XCTAssertFalse(replay.approvalRequired)
        guard case .responded = await bridge.claim(handle: first) else { return XCTFail("The first handle reopened") }
        guard case .response(let firstDelivery) = await delivery(first, to: firstDocument) else { throw Failure.expectedValue }
        let unknown = EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: fixture.request)
        XCTAssertEqual(firstDelivery["response"] as? NSDictionary, unknown.json(messages: .testingEnglish) as NSDictionary)

        try terminal.write(to: defaultProfileURL, options: .atomic)
        guard case .missing = await delivery(second, to: firstDocument),
              case .response(let secondDelivery) = await delivery(second, to: document) else {
            return XCTFail("Only the document owning the checkpoint can receive its RPC result")
        }
        let expected = try XCTUnwrap(result.response(for: secondExecution.permit))
        XCTAssertEqual(secondDelivery["response"] as? NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testRolledBackTransactionKeepsItsResultAfterNonceHoldExpires() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let unsigned = try makeTransactionFixture(id: 77_560)
        let pending = try accepted(await bridge.enqueue(ingress: unsigned.ingress, profileIdentifier: nil)).handle
        let transfer = try makeTransactionFixture(id: 77_561)
        let handle = try accepted(await bridge.enqueue(ingress: transfer.ingress, profileIdentifier: nil)).handle
        let pendingCopy = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        let result = try XCTUnwrap(sent)
        let completed = await completeReviewedExecution(execution, result: result)
        XCTAssertEqual(completed, .persisted)

        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        uptime.value += horizon
        clock.setDate(clock.date.addingTimeInterval(horizon))
        await bridge.performMaintenance()
        guard case .authorized(let next) = try await authorizeAutomaticNonce("0x0", id: 77_562) else {
            return XCTFail("The response window must not extend the nonce hold")
        }
        next.releaseLease()
        try pendingCopy.write(to: defaultProfileURL, options: .atomic)
        let delivery = try await deliveredAuthority(handle)
        let expected = try XCTUnwrap(result.response(for: execution.permit))
        XCTAssertEqual(delivery.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        let expired = try await deliveredAuthority(pending)
        XCTAssertEqual((expired.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
    }

    @MainActor
    func testPrunedTransactionCannotReopenAcrossItsAdmissionAndResponseWindows() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let original = try makeTransactionFixture(id: 77_550)
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let handle = try accepted(await bridge.enqueue(ingress: original.ingress, profileIdentifier: nil)).handle
        let pendingCopy = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let preparation = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(preparation, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)

        let recoveryDeadline = original.request.admissionDeadline.addingTimeInterval(ExtensionBridge.responseExpiry)
        uptime.value += recoveryDeadline.timeIntervalSince(clock.date)
        clock.setDate(recoveryDeadline)
        let otherProfile = UUID()
        let independent = try makeTransactionFixture(id: 77_551, profileIdentifier: otherProfile)
        let pending = try accepted(await bridge.enqueue(ingress: independent.ingress, profileIdentifier: otherProfile)).handle
        await bridge.performMaintenance()
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: index)).isEmpty)
        guard case .snapshot(let beforeRewind) = await bridge.configurationSnapshot(
            configurationKey: original.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected pre-rewind authority") }
        XCTAssertEqual(beforeRewind.version.ethereumNonceEpoch, original.ingress.authority.ethereumNonceEpoch)

        clock.setDate(recoveryDeadline.addingTimeInterval(1))
        try pendingCopy.write(to: defaultProfileURL, options: .atomic)
        await bridge.performMaintenance(profileIdentifier: nil)
        guard case .missing = await bridge.claim(handle: handle) else { return XCTFail("Maintenance must retire the pruned transfer") }
        clock.setDate(recoveryDeadline.addingTimeInterval(-1))
        guard case .snapshot(let rewound) = await bridge.configurationSnapshot(
            configurationKey: original.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected a fresh stamp while the response is still recoverable") }
        XCTAssertNotEqual(rewound.version.ethereumNonceEpoch, beforeRewind.version.ethereumNonceEpoch)
        bridge = makeNonceReservationBridge(uptime: uptime)
        guard case .missing = await bridge.load(handle: handle) else { return XCTFail("A clock rewind alone must not revive a retired transfer") }
        let unknown = EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: original.request).json(messages: .testingEnglish)
        guard case .unauthorized = await bridge.enqueue(ingress: original.ingress, profileIdentifier: nil) else {
            return XCTFail("A lost acknowledgement must not turn a pruned submission into a user rejection")
        }
        try pendingCopy.write(to: defaultProfileURL, options: .atomic)
        let recovered = try await deliveredAuthority(handle)
        XCTAssertEqual(recovered.response as NSDictionary, unknown as NSDictionary)
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)

        clock.setDate(original.request.admissionDeadline.addingTimeInterval(-1))
        guard case .unauthorized(let refreshed, true) = await bridge.enqueue(ingress: original.ingress, profileIdentifier: nil) else {
            return XCTFail("The same attempt must remain fenced after its fingerprint is pruned")
        }
        XCTAssertNotEqual(refreshed.version.ethereumNonceEpoch, original.ingress.authority.ethereumNonceEpoch)
        XCTAssertEqual(refreshed.version.ethereumNonceEpoch, rewound.version.ethereumNonceEpoch)
        bridge = makeNonceReservationBridge(uptime: uptime)
        guard case .snapshot(let current) = await bridge.configurationSnapshot(
            configurationKey: original.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected the new issuance epoch after restart") }
        XCTAssertEqual(current.version, refreshed.version)
        guard case .unauthorized = await bridge.enqueue(ingress: original.ingress, profileIdentifier: nil) else {
            return XCTFail("A second retry must retain its original epoch")
        }
        guard case .found(let stillPending) = await bridge.load(handle: pending),
              case .queued = stillPending.state else { return XCTFail("An admitted review must survive the issuance change") }
        let fresh = try makeTransactionFixture(id: 77_552)
        let freshAdmission = try accepted(await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil))
        XCTAssertEqual(freshAdmission.admissionKind, .new)
        let freshClaim = try approvalClaim(await bridge.claim(handle: freshAdmission.handle))
        let freshExecution = try await reviewedExecution(freshClaim, automaticNonce: "0x1")
        freshExecution.releaseLease()
        try pendingCopy.write(to: defaultProfileURL, options: .atomic)
        guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("The restored row must not reopen its review") }
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testLossOfBothNonceFilesQuarantinesALiveOwnerWithARolledBackProfile() async throws {
        try await verifyPairedNonceFileLoss(ownerReleased: false)
    }

    @MainActor
    func testLossOfBothNonceFilesQuarantinesAReleasedBroadcastCheckpoint() async throws {
        try await verifyPairedNonceFileLoss(ownerReleased: true)
    }

    @MainActor
    func testLiveEthereumBroadcastPreventsRebuildAfterAllNonceFilesAndOwnerNamesDisappear() async throws {
        try await verifyPairedNonceFileLoss(ownerReleased: false, removeOwnerNamesAndWitness: true)
    }

    @MainActor
    private func verifyPairedNonceFileLoss(ownerReleased: Bool, removeOwnerNamesAndWitness: Bool = false) async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_553)
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.removeItem(at: index.deletingPathExtension().appendingPathExtension("sha256"))
        if removeOwnerNamesAndWitness {
            let primary = operationLockURL(handle)
            try FileManager.default.removeItem(at: primary)
            try FileManager.default.removeItem(at: rootURL.appendingPathComponent("ethereum-owner-" + primary.lastPathComponent))
            try FileManager.default.removeItem(at: index.deletingPathExtension().appendingPathExtension("used"))
        }
        if ownerReleased { execution.releaseLease() }
        else { try beforeAdmission.write(to: defaultProfileURL, options: .atomic) }
        bridge = makeNonceReservationBridge(uptime: uptime)
        await bridge.performMaintenance(profileIdentifier: nil)
        let blocked = try await authorizeAutomaticNonce("0x0", id: 77_554)
        XCTAssertEqual(blocked, .retryablePersistenceFailure)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        if !ownerReleased {
            uptime.value += horizon
            let whileHeld = try await authorizeAutomaticNonce("0x0", id: 77_555)
            XCTAssertEqual(whileHeld, .retryablePersistenceFailure)
            if removeOwnerNamesAndWitness {
                let inFlight = try XCTUnwrap(execution.dispatch?.consume())
                execution.releaseLease()
                uptime.value += horizon
                let duringRPC = try await authorizeAutomaticNonce("0x0", id: 77_549)
                XCTAssertEqual(duringRPC, .retryablePersistenceFailure)
                withExtendedLifetime(inFlight) {}
            } else {
                execution.releaseLease()
            }
            await bridge.performMaintenance()
        }
        uptime.value += horizon - 1
        let duringHold = try await authorizeAutomaticNonce("0x0", id: 77_556)
        XCTAssertEqual(duringHold, .retryablePersistenceFailure)
        uptime.value += 1
        guard case .authorized(let fresh) = try await authorizeAutomaticNonce("0x0", id: 77_557) else {
            return XCTFail("A new transaction must be admitted when the previous owner's protection expires")
        }
        fresh.releaseLease()
    }

    @MainActor
    func testPreAdmissionRollbackAndNonceIndexLossRequireFreshTransactionAuthority() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_455)
        let key = fixture.request.configurationKey
        let otherKey = "https://second.example"
        for origin in [key, otherKey] {
            guard case .snapshot(let initial) = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
                return XCTFail("Expected initial origin authority")
            }
            let epoch = try XCTUnwrap(initial.version.ethereumNonceEpoch)
            XCTAssertEqual(initial.json["ethereumNonceEpoch"] as? String, epoch)
        }
        try seedTransactionAuthority(configurationKey: otherKey)
        let unrelated = try makeConnectionFixture(id: 77_456, provider: .solana, host: fixture.request.host)
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let claim = try approvalClaim(await bridge.claim(handle: admission.handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        XCTAssertNotNil(sent)

        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        try Data([0xff]).write(to: index)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        let originalAuthority = try XCTUnwrap(raw["authority"] as? [String: Any])
        let originalEpoch = try XCTUnwrap(originalAuthority["ethereumNonceEpoch"] as? String)
        var replayRaw = raw
        replayRaw["replayOnly"] = true
        let replay = try authorityFixture(replayRaw)
        for retry in [fixture.ingress, replay.ingress] {
            guard case .unavailable = await bridge.enqueue(ingress: retry, profileIdentifier: nil) else {
                return XCTFail("The missing transfer must wait for nonce recovery")
            }
        }
        guard case .snapshot(let readable) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Nonce quarantine must preserve permission reads")
        }
        XCTAssertEqual(readable.ethereumAccount, authorityTestAccount())
        let solana = try accepted(await bridge.enqueue(ingress: unrelated.ingress, profileIdentifier: nil))
        XCTAssertEqual(solana.admissionKind, .new)

        execution.releaseLease()
        await bridge.performMaintenance()
        uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon + 1
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-1))
        let indexReads = LockedTestValue(0)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: { uptime.value }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                if url == index { indexReads.increment() }
                return read(url, limit)
            }
        })
        await bridge.performMaintenance()
        for retry in [fixture.ingress, replay.ingress] {
            guard case .unauthorized(let current, true) = await bridge.enqueue(ingress: retry, profileIdentifier: nil) else {
                return XCTFail("An attempt from before nonce recovery must receive fresh authority")
            }
            XCTAssertNotNil(current.version.ethereumNonceEpoch)
        }
        guard case .snapshot(let fresh) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected refreshed transaction authority")
        }
        let epoch = try XCTUnwrap(fresh.version.ethereumNonceEpoch)
        XCTAssertNotEqual(epoch, originalEpoch)
        XCTAssertEqual(fresh.json["ethereumNonceEpoch"] as? String, epoch)
        guard case .snapshot(let other) = await bridge.configurationSnapshot(configurationKey: otherKey, profileIdentifier: nil) else {
            return XCTFail("Expected refreshed authority for the second origin")
        }
        let otherEpoch = try XCTUnwrap(other.version.ethereumNonceEpoch)
        XCTAssertEqual(other.json["ethereumNonceEpoch"] as? String, otherEpoch)
        XCTAssertNotEqual(epoch, otherEpoch)
        XCTAssertEqual(fresh.ethereumAccount, readable.ethereumAccount)
        let readsAfterRefresh = indexReads.value
        for _ in 0..<3 {
            guard case .snapshot(let repeated) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
                return XCTFail("The recovered authority must remain readable")
            }
            XCTAssertEqual(repeated.version, fresh.version)
        }
        XCTAssertEqual(indexReads.value, readsAfterRefresh)

        var freshRaw = raw
        freshRaw["authority"] = fresh.version.json
        freshRaw["id"] = 77_457
        freshRaw["enqueueAttempt"] = attempt(for: 77_457)
        let freshRequest = try authorityFixture(freshRaw)
        let freshAdmission = try accepted(await bridge.enqueue(ingress: freshRequest.ingress, profileIdentifier: nil))
        XCTAssertEqual(freshAdmission.admissionKind, .new)
        XCTAssertNotEqual(freshAdmission.handle, admission.handle)
        XCTAssertEqual(sender.calls, 1)

        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        let oldLock = operationLockURL(admission.handle)
        if FileManager.default.fileExists(atPath: oldLock.path) { try FileManager.default.removeItem(at: oldLock) }
        try FileManager.default.removeItem(at: index)
        try FileManager.default.removeItem(at: index.deletingPathExtension().appendingPathExtension("sha256"))
        bridge = makeNonceReservationBridge(uptime: uptime)
        await bridge.performMaintenance(profileIdentifier: nil)
        uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon - 1
        guard case .unavailable = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
            return XCTFail("A used journal must enter quarantine even after its last request and lock are gone")
        }
        let blocked = try await authorizeAutomaticNonce("0x0", id: 77_558)
        XCTAssertEqual(blocked, .retryablePersistenceFailure)
        uptime.value += 1
        await bridge.performMaintenance(profileIdentifier: nil)
        guard case .unauthorized(let reset, true) = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
            return XCTFail("Losing both journal files must fence an attempt from the initial epoch")
        }
        let resetEpoch = try XCTUnwrap(reset.version.ethereumNonceEpoch)
        XCTAssertNotEqual(resetEpoch, epoch)
        XCTAssertNotEqual(resetEpoch, originalEpoch)
        guard case .snapshot(let reread) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected a durable new issuance epoch")
        }
        XCTAssertEqual(reread.version, reset.version)
    }

    func testReplayOnlyRejectsMissingOrMismatchedRequests() async throws {
        let replay = try makeFixture(id: 2, replayOnly: true)
        guard case .rejected = await bridge.enqueue(
            ingress: replay.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Recovery must not admit a new request") }

        let admission = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 2).ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(admission.admissionKind, .new)
        for (fixture, profile) in [
            (try makeFixture(id: 2, message: "0x00", replayOnly: true), nil),
            (replay, UUID()),
        ] {
            guard case .rejected = await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: profile).ingress,
                profileIdentifier: profile
            ) else { return XCTFail("Recovery must match the request and profile") }
        }
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: replay.ingress.canonicalData) as? [String: Any])
        raw["replayOnly"] = true
        let foreignOwner = NativeRequestContext.ResponseOwner.document(.init(tabID: 2, frameID: 0,
            documentID: nil, documentSession: attempt(for: 3)))
        guard case .accepted(let foreign) = ExtensionBridge.dappIngressResult(
            request: replay.request, rawObject: raw, responseOwner: foreignOwner
        ), case .rejected = await bridge.enqueue(ingress: foreign, profileIdentifier: nil) else {
            return XCTFail("A foreign document cannot expire the original request")
        }
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected list") }
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots[admission.handle]?.phase, .queued)
    }

    func testReplayOnlyExpiresMatchingQueuedRequestBeforeAcknowledging() async throws {
        for delivered in [false, true] {
            let id = delivered ? 3 : 2
            let fixture = try makeFixture(id: id, name: "requestAccounts")
            let replay = try makeFixture(id: id, name: "requestAccounts", replayOnly: true)
            let original = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            if delivered {
                let recorded = try await recordNativeDelivery(handle: original.handle)
                XCTAssertEqual(recorded, .persisted)
            }
            XCTAssertLessThan(clock.date, fixture.request.admissionDeadline)
            let expired = try accepted(await bridge.enqueue(ingress: replay.ingress, profileIdentifier: nil))
            XCTAssertEqual(expired.handle, original.handle)
            XCTAssertEqual(expired.admissionKind, .replay)
            XCTAssertFalse(expired.approvalRequired)
            let reopened = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .responded = await reopened.claim(handle: original.handle),
                  case .found(let terminal) = await reopened.load(handle: original.handle),
                  case .document(let owner) = fixture.ingress.responseOwner else {
                return XCTFail("The acknowledged expiry must retire the pending approval")
            }
            XCTAssertNil(terminal.nativeDeliveryReceipt)
            let response = try responseJSON(await reopened.prepareResponseDelivery(
                id: id, configurationKey: fixture.request.configurationKey,
                requestToken: original.handle.requestToken, profileIdentifier: nil, access: .document(owner)
            ))
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
            let retry = try accepted(await reopened.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertEqual(retry.handle, original.handle)
            XCTAssertFalse(retry.approvalRequired)
        }
    }

    func testReplayOnlyDoesNotAcknowledgeAnUnpublishedExpiry() async throws {
        let fixture = try makeFixture(id: 2)
        let replay = try makeFixture(id: 2, replayOnly: true)
        let original = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let target = defaultProfileURL
        let failing = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == target { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })
        guard case .unavailable = await failing.enqueue(ingress: replay.ingress, profileIdentifier: nil),
              case .found(let pending) = await bridge.load(handle: original.handle),
              case .queued = pending.state else {
            return XCTFail("Failed expiry publication must keep the recovery attempt retryable")
        }
        let retry = try accepted(await bridge.enqueue(ingress: replay.ingress, profileIdentifier: nil))
        XCTAssertEqual(retry.handle, original.handle)
        XCTAssertFalse(retry.approvalRequired)
    }

    func testReplayOnlyRecoversCompletedResponseAfterAdmissionDeadline() async throws {
        let fixture = try makeFixture(id: 2)
        let replay = try makeFixture(
            id: 2,
            replayOnly: true
        )
        let original = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let completion = await bridge.completeImmediate(
            handle: original.handle,
            resolution: .ethereumRecoveredAddress("signed")
        )
        XCTAssertEqual(completion, .persisted)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL + 1))
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })

        let recovered = try accepted(await bridge.enqueue(
            ingress: replay.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(recovered.handle, original.handle)
        XCTAssertEqual(recovered.revisions, original.revisions)
        XCTAssertEqual(recovered.admissionKind, .replay)
        XCTAssertFalse(recovered.approvalRequired)
        guard case .response(let response) = await bridge.prepareResponseDelivery(
            id: fixture.request.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: recovered.handle.requestToken,
            profileIdentifier: nil, access: .worker
        ) else { return XCTFail("Expected the stored result") }
        XCTAssertEqual((response["response"] as? [String: Any])?["result"] as? String, "signed")
    }

    func testReplayOnlyWaitsForClaimResolutionThenExpiresReleasedRequest() async throws {
        let fixture = try makeTransactionFixture(id: 2)
        let replay = try makeTransactionFixture(id: 2, replayOnly: true)
        let original = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let claim = try approvalClaim(await bridge.claim(handle: original.handle))
        guard case .unavailable = await bridge.enqueue(
            ingress: replay.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("An uncommitted claim must keep admission retrying") }
        let release = await bridge.abandon(claim: claim)
        XCTAssertEqual(release, .persisted)
        guard case .responded = await bridge.claim(handle: original.handle) else {
            return XCTFail("An expired released claim must not require another document poll")
        }
        let expired = try accepted(await bridge.enqueue(ingress: replay.ingress, profileIdentifier: nil))
        XCTAssertEqual(expired.handle, original.handle)
        XCTAssertFalse(expired.approvalRequired)
    }

    @MainActor
    func testReplayOnlyRecoversDroppedBroadcastWithoutRequestingApproval() async throws {
        let fixture = try makeTransactionFixture(id: 3)
        let replay = try makeTransactionFixture(id: 3, replayOnly: true)
        let original = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let nextClaim = try approvalClaim(await bridge.claim(handle: original.handle))
        let permit = try await reviewedExecution(nextClaim)
        let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcasting = try accepted(await bridge.enqueue(
            ingress: replay.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(broadcasting.handle, original.handle)
        XCTAssertFalse(broadcasting.approvalRequired)
        permit.releaseLease()

        let recovered = try accepted(await bridge.enqueue(
            ingress: replay.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(recovered.handle, original.handle)
        XCTAssertFalse(recovered.approvalRequired)
        let response = try responseJSON(await bridge.prepareResponseDelivery(
            id: fixture.request.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: recovered.handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(
            (response["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
    }

    func testReplayOnlyFlagRequiresABoolean() throws {
        let fixture = try makeFixture(id: 2)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: fixture.ingress.canonicalData
        ) as? [String: Any])
        for value: Any in [0, 1, "true", NSNull()] {
            object["replayOnly"] = value
            guard case .invalid = ExtensionBridge.dappIngressResult(
                request: fixture.request,
                rawObject: object, responseOwner: testDocumentResponseOwner
            ) else { return XCTFail("Expected malformed recovery flag rejection") }
        }
    }

    func testNativeDeliveryReceiptIsIdempotentOwnedAndClearedAtCompletion() async throws {
        let fixture = try makeFixture(id: 82, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let firstRuntime = UUID()
        let secondRuntime = UUID()
        let owner = try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: firstRuntime,
            processIdentifier: 42,
            processStartDate: clock.date,
            bundleURL: URL(
                fileURLWithPath:
                    "/Applications/Big Wallet.app/Contents/Helpers/Big Wallet.app"
            ),
            marketingVersion: "1.0.99",
            buildVersion: "148"
        ))

        let firstRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(firstRecord, .persisted)
        let duplicateRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(duplicateRecord, .persisted)
        let conflictingRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: secondRuntime)
        )
        XCTAssertEqual(conflictingRecord, .ownershipLost)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let owned) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected owned delivery") }
        XCTAssertEqual(
            owned.nativeDeliveryReceipt,
            .init(
                nativeDeliveryNonce: admission.nativeDeliveryNonce,
                owner: owner
            )
        )
        guard case .executing = await bridge.claim(handle: admission.handle) else {
            return XCTFail("Native receipt must exclude popup claims")
        }
        let conflictingClear = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: secondRuntime
        )
        XCTAssertEqual(conflictingClear, .ownershipLost)
        let clear = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(clear, .persisted)
        let secondRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: secondRuntime)
        )
        XCTAssertEqual(secondRecord, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let deliveredSnapshot) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected delivery after restart") }
        XCTAssertNil(deliveredSnapshot.nativeApproval)
        XCTAssertNil(deliveredSnapshot.nativeExecutionContext)
        XCTAssertFalse(deliveredSnapshot.hasActiveExecution)
        XCTAssertEqual(
            deliveredSnapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier,
            secondRuntime
        )
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim after fresh approval") }
        XCTAssertTrue(claim.adoptForExecution())
        let completion = await bridge.complete(
            claim: claim,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let completed) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected completed delivery") }
        XCTAssertEqual(completed.phase, .responded)
        XCTAssertNil(completed.nativeDeliveryReceipt)
    }

    func testNativeDeliveryReceiptRequiresOwnerMetadata() throws {
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        let data = try JSONEncoder().encode(receipt)
        XCTAssertEqual(
            try JSONDecoder().decode(NativeDeliveryReceipt.self, from: data),
            receipt
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        for owner: Any? in [nil, NSNull()] {
            object["owner"] = owner
            XCTAssertThrowsError(try JSONDecoder().decode(
                NativeDeliveryReceipt.self,
                from: JSONSerialization.data(withJSONObject: object)
            ))
        }
    }

    func testMalformedReceiptOwnerIsUnavailableWithoutOverwriting() async throws {
        let admission = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 735).ingress,
            profileIdentifier: nil
        ))
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        XCTAssertEqual(recorded, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        let invalidOwners: [Any?] = [
            nil,
            "invalid owner",
            [
                "bundlePath": "/not-an-app",
                "marketingVersion": "1.0.99",
                "buildVersion": "148",
            ],
        ]
        for owner in invalidOwners {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateFirstStoredState("pending") { pending in
                var approval = try XCTUnwrap(pending["approval"] as? [String: Any])
                var delivered = try XCTUnwrap(approval["delivered"] as? [String: Any])
                var receipt = try XCTUnwrap(delivered["_0"] as? [String: Any])
                receipt["owner"] = owner
                delivered["_0"] = receipt
                approval["delivered"] = delivered
                pending["approval"] = approval
            }
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testNativeDeliveryReceiptClearsWhenPendingRequestExpires() async throws {
        let deadline = clock.date.addingTimeInterval(30)
        let fixture = try makeFixture(
            id: 83,
            admissionDeadline: deadline
        )
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        XCTAssertEqual(recorded, .persisted)

        clock.setDate(deadline)
        guard case .found(let expired) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected retained expiration response") }
        XCTAssertEqual(expired.phase, .responded)
        XCTAssertNil(expired.nativeDeliveryReceipt)
    }

    func testNativeDeliveryReceiptVerifiesAmbiguousWrites() async throws {
        final class WriteControl: Sendable {
            let baseIO: ExtensionRequestStoreFiles.IO
            init(baseIO: ExtensionRequestStoreFiles.IO) { self.baseIO = baseIO }
            let throwsRemaining = LockedTestValue(0)

            func write(_ data: Data, to url: URL) throws {
                try baseIO.replace(data, url)
                let fail = url.pathExtension == "state" && throwsRemaining.withValue { remaining in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw Failure.injectedWrite }
            }
        }
        let writes = WriteControl(baseIO: .live(directoryBoundary: rootURL))
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { try writes.write($0, to: $1) }
            }
        )
        let admission = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 84).ingress,
            profileIdentifier: nil
        ))
        let runtime = UUID()

        writes.throwsRemaining.value = 1
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: runtime)
        )
        XCTAssertEqual(recorded, .persisted)

        writes.throwsRemaining.value = 1
        let cleared = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtime
        )
        XCTAssertEqual(cleared, .persisted)
        guard case .found(let snapshot) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected retained admission") }
        XCTAssertNil(snapshot.nativeDeliveryReceipt)
    }

    func testNativeDeliveryOwnerFencesMutations() async throws {
        let firstRuntime = UUID()
        let wrongRuntime = UUID()
        let wrongNonce = NativeDeliveryNonce(value: UUID())

        let claimFixture = try makeFixture(id: 85, name: "requestAccounts")
        let claimAdmission = try accepted(await bridge.enqueue(
            ingress: claimFixture.ingress,
            profileIdentifier: nil
        ))
        let unownedClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let unownedClaim = await bridge.claimNativeExecution(consent: unownedClaimConsent)
        XCTAssertEqual(unownedClaim, .ownershipLost)
        let recordedClaim = await bridge.recordNativeDeliveryReceipt(
            handle: claimAdmission.handle,
            nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedClaim, .persisted)
        let wrongNonceClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: wrongNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let wrongNonceClaim = await bridge.claimNativeExecution(consent: wrongNonceClaimConsent)
        XCTAssertEqual(wrongNonceClaim, .ownershipLost)
        let wrongOwnerClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: wrongRuntime))
        )
        let wrongOwnerClaim = await bridge.claimNativeExecution(consent: wrongOwnerClaimConsent)
        XCTAssertEqual(wrongOwnerClaim, .ownershipLost)
        let claimResultConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let claimResult = await bridge.claimNativeExecution(consent: claimResultConsent)
        guard case .claimed(let nativeClaim) = claimResult else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        guard case .found(let claimedSnapshot) = await bridge.load(
            handle: claimAdmission.handle
        ) else { return XCTFail("Expected claimed execution") }
        XCTAssertNotNil(claimedSnapshot.nativeApproval)
        XCTAssertEqual(
            claimedSnapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier,
            firstRuntime
        )

        let completeFixture = try makeFixture(id: 86)
        let completeAdmission = try accepted(await bridge.enqueue(
            ingress: completeFixture.ingress,
            profileIdentifier: nil
        ))
        let recordedCompletion = await bridge.recordNativeDeliveryReceipt(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedCompletion, .persisted)
        let ownerlessCompletion = await bridge.completeImmediate(
            handle: completeAdmission.handle,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(ownerlessCompletion, .ownershipLost)
        let wrongNonceCompletion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: wrongNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(wrongNonceCompletion, .ownershipLost)
        let wrongOwnerCompletion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: wrongRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(wrongOwnerCompletion, .ownershipLost)
        let completion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .found(let completedSnapshot) = await bridge.load(
            handle: completeAdmission.handle
        ) else { return XCTFail("Expected completed delivery") }
        XCTAssertEqual(completedSnapshot.phase, .responded)
        XCTAssertNil(completedSnapshot.nativeDeliveryReceipt)

        let rejectFixture = try makeFixture(id: 87)
        let rejectAdmission = try accepted(await bridge.enqueue(
            ingress: rejectFixture.ingress,
            profileIdentifier: nil
        ))
        let recordedRejection = await bridge.recordNativeDeliveryReceipt(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedRejection, .persisted)
        let ownerlessRejection = await bridge.reject(
            handle: rejectAdmission.handle
        )
        XCTAssertEqual(ownerlessRejection, .ownershipLost)
        let wrongNonceRejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: wrongNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(wrongNonceRejection, .ownershipLost)
        let wrongOwnerRejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: wrongRuntime
        )
        XCTAssertEqual(wrongOwnerRejection, .ownershipLost)
        let rejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(rejection, .persisted)
        guard case .found(let rejectedSnapshot) = await bridge.load(
            handle: rejectAdmission.handle
        ) else { return XCTFail("Expected rejected delivery") }
        XCTAssertEqual(rejectedSnapshot.phase, .responded)
        XCTAssertNil(rejectedSnapshot.nativeDeliveryReceipt)
    }

    func testNativeDeliveryOwnerMutationsVerifyAmbiguousWrites() async throws {
        final class WriteControl: Sendable {
            let baseIO: ExtensionRequestStoreFiles.IO
            init(baseIO: ExtensionRequestStoreFiles.IO) { self.baseIO = baseIO }
            let throwsRemaining = LockedTestValue(0)

            func write(_ data: Data, to url: URL) throws {
                try baseIO.replace(data, url)
                let fail = url.pathExtension == "state" && throwsRemaining.withValue { remaining in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw Failure.injectedWrite }
            }
        }
        let writes = WriteControl(baseIO: .live(directoryBoundary: rootURL))
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { try writes.write($0, to: $1) }
            }
        )
        let firstRuntime = UUID()

        let claimFixture = try makeFixture(id: 88, name: "requestAccounts")
        let claimAdmission = try accepted(await bridge.enqueue(
            ingress: claimFixture.ingress,
            profileIdentifier: nil
        ))
        let claimReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: claimAdmission.handle,
            nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(claimReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let claimResultConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let claimResult = await bridge.claimNativeExecution(consent: claimResultConsent)
        XCTAssertEqual(claimResult, .unavailable)
        let recovered = try responseJSON(await bridge.prepareResponseDelivery(
            id: claimAdmission.handle.id,
            configurationKey: claimFixture.request.configurationKey,
            requestToken: claimAdmission.handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((recovered["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])

        let completeFixture = try makeFixture(id: 89)
        let completeAdmission = try accepted(await bridge.enqueue(
            ingress: completeFixture.ingress,
            profileIdentifier: nil
        ))
        let completeReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(completeReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let completed = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(completed, .persisted)

        let rejectFixture = try makeFixture(id: 91)
        let rejectAdmission = try accepted(await bridge.enqueue(
            ingress: rejectFixture.ingress,
            profileIdentifier: nil
        ))
        let rejectReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(rejectReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let rejected = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(rejected, .persisted)

    }

    func testExpiredFirstArrivalDoesNotPersist() async throws {
        let fixture = try makeFixture(
            id: 90,
            admissionDeadline: clock.date
        )

        guard case .expired = await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected expired admission") }
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected available profile") }
        XCTAssertTrue(snapshots.isEmpty)
    }

    func testPendingAdmissionExpiresWhenProfileReadCrossesDeadline() async throws {
        let fixture = try makeFixture(id: 91, admissionDeadline: clock.date.addingTimeInterval(1))
        let deadline = fixture.request.admissionDeadline
        let testClock = try XCTUnwrap(clock)
        let reads = LockedTestValue(0)
        let target = defaultProfileURL
        let originalProfile = try Data(contentsOf: target)
        let testBridge = makeBridge(clock: { testClock.date }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if url == target {
                    reads.increment()
                    testClock.setDate(deadline)
                }
                return data
            }
        })

        let result = await testBridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
        XCTAssertGreaterThan(reads.value, 0)
        guard case .expired = result else {
            return XCTFail("A pending request expiring during its profile read must not be admitted")
        }
        XCTAssertEqual(try Data(contentsOf: target), originalProfile)
    }

    func testAdmissionDeadlineDispositionUsesOneBoundedWindow() {
        XCTAssertEqual(
            ExtensionBridge.admissionDeadlineDisposition(clock.date, now: clock.date),
            .expired
        )
        XCTAssertEqual(
            ExtensionBridge.admissionDeadlineDisposition(
                clock.date.addingTimeInterval(ExtensionBridge.requestTTL),
                now: clock.date
            ),
            .admissible
        )
        XCTAssertEqual(
            ExtensionBridge.admissionDeadlineDisposition(
                clock.date.addingTimeInterval(
                    ExtensionBridge.requestTTL +
                        ExtensionBridge.admissionDeadlineFutureSkew + 1
                ),
                now: clock.date
            ),
            .invalid
        )
    }

    func testAdmissionDeadlineRequiresPositiveSafeIntegerMilliseconds() throws {
        let fixture = try makeFixture(id: 93)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: fixture.ingress.canonicalData
            ) as? [String: Any]
        )

        for invalid in [
            0,
            9_007_199_254_740_992,
            true,
            1.5,
        ] as [Any] {
            object["admissionDeadline"] = invalid
            XCTAssertNil(SafariRequest(json: object))
        }
    }

    func testAdmissionDeadlineCannotChangeAcrossRetries() async throws {
        let attempt = String(repeating: "d", count: 32)
        let original = try makeFixture(id: 91, enqueueAttempt: attempt)
        let changed = try makeFixture(
            id: 91,
            enqueueAttempt: attempt,
            admissionDeadline: clock.date.addingTimeInterval(
                ExtensionBridge.requestTTL - 1
            )
        )
        _ = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))

        guard case .rejected = await bridge.enqueue(
            ingress: changed.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected deadline mismatch rejection") }
    }

    func testExcessivelyFutureAdmissionDeadlineIsRejected() async throws {
        let fixture = try makeFixture(
            id: 92,
            admissionDeadline: clock.date.addingTimeInterval(
                ExtensionBridge.requestTTL + 61
            )
        )

        guard case .rejected = await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected future deadline rejection") }
    }

    func testAttemptReuseWithDifferentPayloadFailsClosed() async throws {
        let attempt = String(repeating: "1", count: 32)
        let original = try makeFixture(id: 3, enqueueAttempt: attempt, message: "0x01")
        let changed = try makeFixture(id: 3, enqueueAttempt: attempt, message: "0x02")
        _ = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        guard case .rejected = await bridge.enqueue(
            ingress: changed.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected conflicting retry rejection") }
    }

    func testAttemptRetryReturnsOriginalRevisionsAcrossRevisionDrift() async throws {
        let attempt = String(repeating: "2", count: 32)
        let original = try makeFixture(
            id: 4,
            name: "requestAccounts",
            enqueueAttempt: attempt
        )
        var changedAuthority = try XCTUnwrap(JSONSerialization.jsonObject(with: original.ingress.canonicalData) as? [String: Any])
        changedAuthority["authority"] = ["context": original.ingress.authority.context, "revisions": ["ethereum": 1, "solana": 0]]
        let changedRevisions = try authorityFixture(changedAuthority)
        let admitted = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let retry = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(admitted.admissionKind, .new)
        XCTAssertEqual(retry.admissionKind, .replay)
        XCTAssertEqual(retry.handle, admitted.handle)
        XCTAssertEqual(retry.revisions, admitted.revisions)
        guard case .found(let stored) = await bridge.load(handle: admitted.handle) else {
            return XCTFail("Expected stored request")
        }
        XCTAssertEqual(stored.revisions, admitted.revisions)
        let revisionRetry = try accepted(await bridge.enqueue(
            ingress: changedRevisions.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(revisionRetry.admissionKind, .replay)
        XCTAssertEqual(revisionRetry.handle, admitted.handle)
        XCTAssertEqual(revisionRetry.revisions, admitted.revisions)
        XCTAssertEqual(admitted.revisions.ethereum, 0)
    }

    func testStoredBodyFingerprintMismatchFailsClosed() async throws {
        _ = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 5, name: "requestAccounts").ingress,
            profileIdentifier: nil
        ))
        try mutateFirstStoredRecord { record in
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var pending = try XCTUnwrap(state["pending"] as? [String: Any])
            var request = try XCTUnwrap(pending["request"] as? [String: Any])
            request["bodyData"] = try JSONSerialization.data(withJSONObject: ["address": "", "unexpected": true], options: [.sortedKeys])
            pending["request"] = request
            state["pending"] = pending
            record["state"] = state
        }

        guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected changed body fingerprint to fail closed")
        }
    }

    func testManualSwitchReplayKeepsNativeContextAcrossBrowserConfigurationDrift() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 404, chainId: "0xa")
        let authority = try await removalSnapshot()
        let attempt = String(repeating: "e", count: 32)
        let original = try makeManualFixture(
            id: 405,
            enqueueAttempt: attempt,
            latestConfigurations: [[
                "provider": "ethereum",
                "chainId": "0x1",
                "results": ["0x0000000000000000000000000000000000000001"],
            ]]
        )
        let drifted = try makeManualFixture(
            id: 405,
            enqueueAttempt: attempt,
            latestConfigurations: []
        )

        let admitted = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let replay = try accepted(await bridge.enqueue(
            ingress: drifted.ingress,
            profileIdentifier: nil
        ))

        XCTAssertEqual(admitted.admissionKind, .new)
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, admitted.handle)
        XCTAssertEqual(replay.nativeDeliveryNonce, admitted.nativeDeliveryNonce)
        XCTAssertEqual(replay.revisions, admitted.revisions)
        XCTAssertNil(original.request.accountSelectionContext)
        guard case .found(let stored) = await bridge.load(
            handle: admitted.handle
        ), let request = stored.request, case .unknown = request.body else {
            return XCTFail("Expected original manual switch")
        }
        XCTAssertEqual(request.accountSelectionContext, SafariRequest.AccountSelectionContext(authority: authority))
        XCTAssertEqual(request.admissionDeadline, original.request.admissionDeadline)
        let profile = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL)
        )
        let record = try XCTUnwrap(profile.records.first { $0.handle == admitted.handle })
        XCTAssertEqual(record.state.request?.bodyData, Data("{}".utf8))
        XCTAssertNil(record.state.request?.request(for: record).accountSelectionContext)
        let claim = try approvalClaim(await bridge.claim(handle: admitted.handle))
        XCTAssertEqual(claim.request.accountSelectionContext, request.accountSelectionContext)
        let abandoned = await bridge.abandon(claim: claim)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testManualSwitchDoesNotRebuildItsReviewAfterAuthorityChanges() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 406)
        let manual = try makeManualFixture(id: 407, enqueueAttempt: attempt(for: 407))
        let admitted = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil))
        guard case .found(let snapshot) = await bridge.load(handle: admitted.handle),
              let binding = snapshot.requestBinding else {
            return XCTFail("Expected admitted manual switch")
        }
        let context = try XCTUnwrap(binding.request.accountSelectionContext)
        let version = try XCTUnwrap(binding.request.authority)
        guard case .revoked = await bridge.revoke(
            configurationKey: manual.request.configurationKey, provider: .ethereum,
            attempt: attempt(for: 408), expected: version, profileIdentifier: nil
        ) else { return XCTFail("Expected native authority revocation") }

        let replay = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, admitted.handle)
        XCTAssertFalse(replay.approvalRequired)
        guard case .found(let completed) = await bridge.load(handle: admitted.handle),
              case .responded = completed.state else {
            return XCTFail("Changed authority must retire the original manual review")
        }
        XCTAssertNil(completed.requestBinding)
        XCTAssertEqual(binding.request.accountSelectionContext, context)
        XCTAssertEqual(context.ethereumAccount, account)
        let response = try await deliveredAuthority(admitted.handle)
        XCTAssertEqual((response.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        let acknowledged = await bridge.acknowledgeResponse(
            handle: admitted.handle, configurationKey: manual.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)

        let fresh = try makeManualFixture(id: 409, enqueueAttempt: attempt(for: 409))
        let freshHandle = try accepted(await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil)).handle
        guard case .found(let refreshed) = await bridge.load(handle: freshHandle) else {
            return XCTFail("Expected a new manual switch after revocation")
        }
        let refreshedContext = try XCTUnwrap(refreshed.request?.accountSelectionContext)
        XCTAssertTrue(refreshedContext.connectedAccounts.isEmpty)
        XCTAssertNotEqual(refreshed.request?.authority, binding.request.authority)
    }

    func testConcurrentManualSwitchAttemptsCoalesceAcrossStoreInstances() async throws {
        let first = try makeManualFixture(
            id: 410,
            enqueueAttempt: attempt(for: 410),
            latestConfigurations: []
        )
        let second = try makeManualFixture(
            id: 411,
            enqueueAttempt: attempt(for: 411),
            latestConfigurations: []
        )
        let firstBridge = try XCTUnwrap(bridge)
        let now = clock.date
        let secondBridge = makeBridge(clock: { now })
        async let firstResult = firstBridge.enqueue(
            ingress: first.ingress,
            profileIdentifier: nil
        )
        async let secondResult = secondBridge.enqueue(
            ingress: second.ingress,
            profileIdentifier: nil
        )
        let admissions = try await [accepted(firstResult), accepted(secondResult)]
        XCTAssertEqual(admissions[0].handle, admissions[1].handle)
        XCTAssertEqual(admissions.filter { $0.admissionKind == .new }.count, 1)
        XCTAssertEqual(admissions.filter { $0.admissionKind == .coalesced }.count, 1)
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected native switch") }
        XCTAssertEqual(snapshots.count, 1)
    }

    func testManualSwitchCoalescingRetainsCanonicalIdentityAndOriginalRevisions() async throws {
        let original = try makeManualFixture(
            id: 412,
            enqueueAttempt: attempt(for: 412),
            latestConfigurations: [[
                "provider": "ethereum",
                "chainId": "0x1",
                "results": ["0x0000000000000000000000000000000000000001"],
            ]]
        )
        let first = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let next = try makeManualFixture(
            id: 413,
            enqueueAttempt: attempt(for: 413),
            latestConfigurations: []
        )
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let resumed = try accepted(await observer.enqueue(
            ingress: next.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(resumed.admissionKind, .coalesced)
        XCTAssertEqual(resumed.handle, first.handle)
        XCTAssertEqual(resumed.nativeDeliveryNonce, first.nativeDeliveryNonce)
        XCTAssertEqual(resumed.revisions, first.revisions)
        XCTAssertTrue(resumed.approvalRequired)
        guard case .found(let snapshot) = await observer.load(handle: resumed.handle),
              let request = snapshot.request, case .unknown = request.body else {
            return XCTFail("Expected original switch request")
        }
        XCTAssertEqual(snapshot.enqueueAttempt, original.request.enqueueAttempt)
        let context = try XCTUnwrap(request.accountSelectionContext)
        XCTAssertTrue(context.connectedAccounts.isEmpty)
        XCTAssertEqual(context.ethereumChainId, "0x1")
        XCTAssertEqual(request.admissionDeadline, original.request.admissionDeadline)

        let mismatchedAttempt = try makeManualFixture(
            id: 414,
            enqueueAttempt: original.request.enqueueAttempt,
            latestConfigurations: []
        )
        guard case .rejected = await observer.enqueue(
            ingress: mismatchedAttempt.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Exact-attempt mismatches must still be rejected") }
    }

    func testCompletedManualSwitchCoalescesUntilItsResponseIsAcknowledged() async throws {
        let original = try makeManualFixture(
            id: 415,
            enqueueAttempt: attempt(for: 415),
            latestConfigurations: []
        )
        let first = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let completion = await bridge.completeImmediate(handle: first.handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let next = try makeManualFixture(
            id: 416,
            enqueueAttempt: attempt(for: 416),
            latestConfigurations: []
        )
        let recovered = try accepted(await bridge.enqueue(
            ingress: next.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(recovered.admissionKind, .coalesced)
        XCTAssertEqual(recovered.handle, first.handle)
        XCTAssertEqual(recovered.revisions, first.revisions)
        XCTAssertFalse(recovered.approvalRequired)
        let acknowledgement = await bridge.acknowledgeResponse(
            handle: recovered.handle,
            configurationKey: original.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledgement, .persisted)
        let fresh = try accepted(await bridge.enqueue(
            ingress: next.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(fresh.admissionKind, .new)
        XCTAssertEqual(fresh.handle.id, next.request.id)
        XCTAssertNotEqual(fresh.handle, first.handle)
    }

    func testManualSwitchCoalescingIsScopedToProfileAndOrigin() async throws {
        let first = try makeManualFixture(
            id: 417,
            enqueueAttempt: attempt(for: 417),
            latestConfigurations: []
        )
        let original = try accepted(await bridge.enqueue(
            ingress: first.ingress,
            profileIdentifier: nil
        ))
        let otherIdentifier = UUID()
        let otherProfile = try accepted(await bridge.enqueue(
            ingress: try profileFixture(first, profileIdentifier: otherIdentifier).ingress,
            profileIdentifier: otherIdentifier
        ))
        XCTAssertEqual(otherProfile.admissionKind, .new)
        XCTAssertNotEqual(otherProfile.handle, original.handle)

        let http = try makeManualFixture(
            id: 418,
            enqueueAttempt: attempt(for: 418),
            latestConfigurations: [],
            configurationKey: "http://wallet.example"
        )
        let otherOrigin = try accepted(await bridge.enqueue(
            ingress: http.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(otherOrigin.admissionKind, .new)
        XCTAssertNotEqual(otherOrigin.handle, original.handle)

        for id in 419...420 {
            let ordinary = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id).ingress,
                profileIdentifier: nil
            ))
            XCTAssertEqual(ordinary.admissionKind, .new)
            XCTAssertEqual(ordinary.handle.id, id)
        }
    }

    func testExpiredNewManualIntentDoesNotCoalesceWithExistingWork() async throws {
        let original = try makeManualFixture(
            id: 421,
            enqueueAttempt: attempt(for: 421),
            latestConfigurations: []
        )
        _ = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let expired = try makeManualFixture(
            id: 422,
            enqueueAttempt: attempt(for: 422),
            latestConfigurations: [],
            admissionDeadline: clock.date.addingTimeInterval(-1)
        )
        guard case .expired = await bridge.enqueue(
            ingress: expired.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expired new intent must not acquire a stored handle") }
    }

    func testRecoveryDiscoveryDescribesStoredStatesAndRequiresExactIdentity()
        async throws {
        let pending = try makeManualFixture(
            id: 430,
            enqueueAttempt: attempt(for: 430),
            latestConfigurations: []
        )
        let pendingHandle = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        )).handle
        let approved = try makeManualFixture(
            id: 431,
            enqueueAttempt: attempt(for: 431),
            latestConfigurations: [],
            host: "approved.example",
            configurationKey: "https://approved.example"
        )
        let approvedHandle = try accepted(await bridge.enqueue(
            ingress: approved.ingress,
            profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: approvedHandle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: approvedHandle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        let completed = try makeManualFixture(
            id: 432,
            enqueueAttempt: attempt(for: 432),
            latestConfigurations: [],
            host: "completed.example",
            configurationKey: "https://completed.example"
        )
        let completedHandle = try accepted(await bridge.enqueue(
            ingress: completed.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let ordinary = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 433).ingress,
            profileIdentifier: nil
        )).handle
        let foreignProfile = UUID()
        let foreign = try accepted(await bridge.enqueue(
            ingress: try profileFixture(pending, profileIdentifier: foreignProfile).ingress,
            profileIdentifier: foreignProfile
        )).handle

        let page = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: page.map {
            ($0.handle, $0.state)
        }), [pendingHandle: .pending, approvedHandle: .approved,
             completedHandle: .completed, ordinary: .pending])
        XCTAssertEqual(Set(page.filter(\.manual).map(\.handle)), [
            pendingHandle, approvedHandle, completedHandle,
        ])
        for request in page {
            XCTAssertEqual(Set(request.json.keys), [
                "id", "configurationKey", "requestToken", "manual", "state",
            ])
        }
        let pendingDescriptor = try XCTUnwrap(page.first { $0.handle == pendingHandle })
        XCTAssertEqual(pendingDescriptor.configurationKey, pending.request.configurationKey)
        guard case .found(let completedSnapshot) = await bridge.load(handle: completedHandle) else {
            return XCTFail("Expected completed switch snapshot")
        }
        XCTAssertNil(completedSnapshot.request)
        XCTAssertEqual(completedSnapshot.phase, .responded)

        for (handle, origin) in [
            (pendingHandle, "https://other.example"),
            (RequestHandle(
                id: foreign.id,
                token: foreign.token,
                profileIdentifier: nil
            ), pending.request.configurationKey),
        ] {
            guard case .missing = await bridge.responseStatus(
                handle: handle,
                configurationKey: origin, access: .worker
            ) else { return XCTFail("Status reads must require exact origin and profile") }
        }
        let acknowledged = await bridge.acknowledgeResponse(
            handle: completedHandle,
            configurationKey: completed.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        guard case .found(let acknowledgedSnapshot) = await bridge.load(handle: completedHandle) else {
            return XCTFail("Acknowledged responses must remain readable")
        }
        XCTAssertEqual(acknowledgedSnapshot.phase, .responded)
        let acknowledgedStatus = await bridge.responseStatus(
            handle: completedHandle,
            configurationKey: completed.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledgedStatus, .ready)
        let remaining = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Set(remaining.map(\.handle)), [pendingHandle, approvedHandle, ordinary])
        let foreignPage = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: foreignProfile
        ))
        XCTAssertEqual(foreignPage.map(\.handle), [foreign])

        try Data("corrupt profile".utf8).write(to: defaultProfileURL, options: .atomic)
        guard case .unavailable = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("Corrupt storage must not look like an empty recovery queue")
        }
        guard case .unavailable = await bridge.load(handle: completedHandle) else {
            return XCTFail("Corrupt storage must not look like a missing request")
        }
    }

    @MainActor
    func testManualSwitchCapacityPreservesCompletedSelectionsAndCoalescesWhenFull() async throws {
        var handles = [RequestHandle]()
        for id in 470..<(470 + ExtensionBridge.maximumRequests) {
            let manual = try makeManualFixture(
                id: id,
                enqueueAttempt: attempt(for: id),
                latestConfigurations: [],
                host: "wallet\(id).example",
                configurationKey: "https://wallet\(id).example"
            )
            let handle = try accepted(await bridge.enqueue(
                ingress: manual.ingress,
                profileIdentifier: nil
            )).handle
            handles.append(handle)
            let completed = try await completeApprovedSelection(handle: handle, accounts: [authorityTestAccount()])
            XCTAssertEqual(completed, .persisted)
            clock.setDate(clock.date.addingTimeInterval(0.125))
        }
        let before = try Data(contentsOf: defaultProfileURL)
        let incoming = try makeManualFixture(
            id: 490,
            enqueueAttempt: attempt(for: 490),
            latestConfigurations: [],
            host: "next.example",
            configurationKey: "https://next.example"
        )
        guard case .manualSwitchCapacityReached = await bridge.enqueue(
            ingress: incoming.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("A full manual-switch inbox must reject new work") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        let coalesced = try makeManualFixture(
            id: 491,
            enqueueAttempt: attempt(for: 491),
            latestConfigurations: [],
            host: "wallet470.example",
            configurationKey: "https://wallet470.example"
        )
        let replay = try accepted(await bridge.enqueue(
            ingress: coalesced.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(replay.handle, handles[0])
        XCTAssertEqual(replay.admissionKind, .coalesced)
        let requests = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil)).filter(\.manual)
        XCTAssertEqual(Set(requests.map(\.handle)), Set(handles))
        XCTAssertTrue(requests.allSatisfy { $0.state == .completed })
        let acknowledged = await bridge.acknowledgeResponse(
            handle: handles[0], configurationKey: "https://wallet470.example", access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        _ = try accepted(await bridge.enqueue(ingress: incoming.ingress, profileIdentifier: nil))
    }

    func testPendingManualSwitchesReachCapacityBeforeGenericActiveLimit() async throws {
        for id in 800..<809 {
            let manual = try makeManualFixture(
                id: id,
                enqueueAttempt: attempt(for: id),
                latestConfigurations: [],
                host: "pending\(id).example",
                configurationKey: "https://pending\(id).example"
            )
            let result = await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)
            if id < 808 {
                _ = try accepted(result)
            } else {
                guard case .manualSwitchCapacityReached = result else {
                    return XCTFail("The ninth manual switch must report capacity")
                }
            }
        }
    }

    @MainActor
    func testManualSwitchCompletionSurvivesAdmissionBytePressure() async throws {
        let manual = try makeManualFixture(
            id: 810,
            enqueueAttempt: attempt(for: 810),
            latestConfigurations: []
        )
        let handle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let completed = try await completeApprovedSelection(handle: handle, accounts: [authorityTestAccount()])
        XCTAssertEqual(completed, .persisted)
        clock.setDate(clock.date.addingTimeInterval(0.125))
        let ordinary = try await fillCompletedByteCapacity(startingID: 100)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew))
        _ = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 1000, host: "new.example").ingress,
            profileIdentifier: nil
        ))
        guard case .missing = await bridge.load(handle: ordinary[0].handle) else {
            return XCTFail("The test must exercise completed-record eviction")
        }
        guard case .found(let retained) = await bridge.load(handle: handle) else {
            return XCTFail("An unacknowledged selection must survive admission pressure")
        }
        XCTAssertEqual(retained.phase, .responded)
    }

    func testAuthorityOriginLengthIsBoundedBeforeAllocatingRows() async throws {
        let origin = "file:///tmp/" + String(repeating: "a", count: 4_096)
        guard case .unavailable = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            return XCTFail("Oversized origin must not allocate authority state")
        }
        let fixture = try makeFixture(id: 500)
        XCTAssertEqual((try storedProfile()["origins"] as? [String: Any])?.count, 0)
        XCTAssertEqual(fixture.ingress.authority.revisions.ethereum, 0)
    }

    func testCompletedRecordWithInvalidRevisionsFailsClosed() async throws {
        let fixture = try makeFixture(id: 6)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        try mutateFirstStoredRecord { record in
            var authority = try XCTUnwrap(record["authority"] as? [String: Any])
            authority["revisions"] = ["ethereum": -1, "solana": 0]
            record["authority"] = authority
        }

        guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected invalid completed revisions to fail closed")
        }
        guard case .unavailable = await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected invalid completed retry to fail closed") }
    }

    func testSchemefulOriginsHaveIndependentCapacity() async throws {
        for id in 200..<204 {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(
                    id: id,
                    configurationKey: "https://wallet.example"
                ).ingress,
                profileIdentifier: nil
            ))
        }
        for id in 204..<208 {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(
                    id: id,
                    configurationKey: "http://wallet.example"
                ).ingress,
                profileIdentifier: nil
            ))
        }
        guard case .rejected = await bridge.enqueue(
            ingress: try makeFixture(
                id: 208,
                configurationKey: "https://wallet.example"
            ).ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected per-origin rejection") }
    }

    func testSnapshotSequencePreservesFIFOWhenTimestampsTie() async throws {
        for id in 300..<304 {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "\(id).example").ingress,
                profileIdentifier: nil
            ))
        }
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected snapshots") }
        let fifo = snapshots.values.sorted { left, right in
            if left.createdAt != right.createdAt {
                return left.createdAt < right.createdAt
            }
            return left.sequence < right.sequence
        }
        XCTAssertEqual(fifo.map(\.handle.id), [300, 301, 302, 303])
        XCTAssertEqual(fifo.map(\.sequence), [0, 1, 2, 3])
    }

    func testActiveCapacityIsEightPerProfileAndFourPerOrigin() async throws {
        for id in 0..<ExtensionBridge.maximumRequestsPerHost {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "one.example").ingress,
                profileIdentifier: nil
            ))
        }
        guard case .rejected = await bridge.enqueue(
            ingress: try makeFixture(id: 100, host: "one.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected origin capacity rejection") }

        for id in 4..<ExtensionBridge.maximumRequests {
            _ = try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "two.example").ingress,
                profileIdentifier: nil
            ))
        }
        guard case .rejected = await bridge.enqueue(
            ingress: try makeFixture(id: 101, host: "three.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected profile capacity rejection") }
    }

    func testSequentialCompletionsKeepReplayWithoutExhaustingActiveCapacity() async throws {
        var completed = [(fixture: Fixture, handle: RequestHandle)]()
        for id in 0..<64 {
            let fixture = try makeFixture(id: id)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let result = await bridge.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(result, .persisted)
            completed.append((fixture, handle))
        }
        let oldest = try XCTUnwrap(completed.first)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let replay = try accepted(await observer.enqueue(
            ingress: oldest.fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(replay.handle, oldest.handle)
        XCTAssertFalse(replay.approvalRequired)
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            id: oldest.handle.id,
            configurationKey: oldest.fixture.request.configurationKey,
            requestToken: oldest.handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(recovered["result"] as? String, "0xsigned")

        var activeHandles = Set<RequestHandle>()
        for id in 1000..<(1000 + ExtensionBridge.maximumRequestsPerHost) {
            activeHandles.insert(try accepted(await observer.enqueue(
                ingress: makeFixture(id: id).ingress,
                profileIdentifier: nil
            )).handle)
        }
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 2000).ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged per-origin active limit") }
        for id in 3000..<(3000 + ExtensionBridge.maximumRequests - activeHandles.count) {
            activeHandles.insert(try accepted(await observer.enqueue(
                ingress: makeFixture(id: id, host: "other.example").ingress,
                profileIdentifier: nil
            )).handle)
        }
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 4000, host: "third.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged global active limit") }
        guard case .available(let snapshots) = await observer.list(profileIdentifier: nil)
        else { return XCTFail("Expected bounded snapshots") }
        XCTAssertEqual(snapshots.count, ExtensionBridge.maximumRetainedRequests)
        XCTAssertTrue(activeHandles.isSubset(of: Set(snapshots.keys)))
        XCTAssertNotNil(snapshots[oldest.handle])
        let newest = try XCTUnwrap(completed.last)
        XCTAssertNil(snapshots[newest.handle])
        guard case .found = await observer.load(handle: newest.handle) else {
            return XCTFail("Expected unlisted completion to remain replayable")
        }
    }

    func testResponseAcknowledgmentHidesListingButPreservesReplayAfterRestart() async throws {
        let fixture = try makeFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        XCTAssertEqual(
            try firstStoredState("completed")["acknowledged"] as? Bool,
            false
        )
        guard case .available(let initial) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected unacknowledged listing") }
        XCTAssertNotNil(initial[handle])

        clock.setDate(clock.date.addingTimeInterval(60))
        let acknowledged = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        XCTAssertEqual(
            try firstStoredState("completed")["acknowledged"] as? Bool,
            true
        )
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .available(let listed) = await observer.list(profileIdentifier: nil)
        else { return XCTFail("Expected acknowledged listing") }
        XCTAssertTrue(listed.isEmpty)
        let replay = try accepted(await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertFalse(replay.approvalRequired)
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(recovered["result"] as? String, "0xsigned")
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let repeated = await failingWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(repeated, .persisted)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry - 60))
        guard case .missing = await observer.load(handle: handle) else {
            return XCTFail("Acknowledgment must not extend response expiry")
        }
    }

    func testUnacknowledgedResponsesDrainInBoundedOldestFirstBatches() async throws {
        var completed = [RequestHandle]()
        for id in 0..<40 {
            let fixture = try makeFixture(id: id)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let completion = await bridge.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(completion, .persisted)
            completed.append(handle)
        }
        var active = Set<RequestHandle>()
        for id in 1000..<(1000 + ExtensionBridge.maximumRequestsPerHost) {
            active.insert(try accepted(await bridge.enqueue(
                ingress: makeFixture(id: id).ingress,
                profileIdentifier: nil
            )).handle)
        }
        var acknowledged = [RequestHandle]()
        for _ in 0..<5 {
            let observer = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .available(let snapshots) = await observer.list(profileIdentifier: nil)
            else { return XCTFail("Expected recoverable response batch") }
            XCTAssertLessThanOrEqual(snapshots.count, ExtensionBridge.maximumRetainedRequests)
            XCTAssertTrue(active.isSubset(of: Set(snapshots.keys)))
            let responses = snapshots.values.filter {
                $0.phase == .responded
            }.sorted { $0.sequence < $1.sequence }
            for response in responses {
                let result = await observer.acknowledgeResponse(
                    handle: response.handle,
                    configurationKey: response.configurationKey, access: .worker
                )
                XCTAssertEqual(result, .persisted)
                acknowledged.append(response.handle)
            }
        }
        XCTAssertEqual(acknowledged, completed)
        guard case .available(let remaining) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected drained response listing") }
        XCTAssertEqual(Set(remaining.keys), active)
        for handle in completed {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("Draining responses must retain replay data")
            }
            XCTAssertEqual(snapshot.phase, .responded)
        }
    }

    func testResponseAcknowledgmentRetriesFailedWritesAndVerifiesAmbiguousWrites() async throws {
        let fixture = try makeFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let failed = await failingWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(failed, .retryablePersistenceFailure)
        guard case .available(let unacknowledged) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected failed acknowledgment to remain recoverable") }
        XCTAssertNotNil(unacknowledged[handle])

        let ambiguousWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try baseIO.replace(data, url)
                throw Failure.injectedWrite
            }
            }
        )
        let persisted = await ambiguousWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(persisted, .persisted)
        guard case .available(let acknowledged) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected verified acknowledgment") }
        XCTAssertTrue(acknowledged.isEmpty)
    }

    func testAmbiguousCompletionRequiresExactBytesFromASafeBoundedRead() async throws {
        let callbackRootURL = rootURL!
        enum ReadBack: CaseIterable {
            case exact, stale, altered, missing, symbolicLink, unreadable
            case oversizedFile, oversizedData, emptyData
        }
        for mode in ReadBack.allCases {
            let profileIdentifier = UUID()
            let fixture = try makeFixture(id: 741)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress,
                profileIdentifier: profileIdentifier
            )).handle
            let targetURL = profileURL(profileIdentifier)
            let recovering = LockedTestValue(false)
            let recoveryReads = LockedTestValue(0)
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                    guard url == targetURL else {
                        return try baseIO.replace(data, url)
                    }
                    recovering.value = true
                    switch mode {
                    case .stale:
                        break
                    case .altered:
                        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                            from: data,
                            options: [],
                            format: nil
                        ) as? [String: Any])
                        var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                        var state = try XCTUnwrap(records[0]["state"] as? [String: Any])
                        var completed = try XCTUnwrap(state["completed"] as? [String: Any])
                        completed["acknowledged"] = true
                        state["completed"] = completed
                        records[0]["state"] = state
                        profile["records"] = records
                        let altered = try PropertyListSerialization.data(
                            fromPropertyList: profile,
                            format: .binary,
                            options: 0
                        )
                        try baseIO.replace(altered, url)
                    case .missing:
                        try FileManager.default.removeItem(at: url)
                    case .symbolicLink:
                        let otherURL = callbackRootURL.appendingPathComponent("readback-target")
                        try data.write(to: otherURL, options: .atomic)
                        try FileManager.default.removeItem(at: url)
                        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: otherURL)
                    case .exact, .unreadable, .oversizedFile, .oversizedData, .emptyData:
                        try baseIO.replace(data, url)
                    }
                    throw Failure.injectedWrite
                }
                    io.readSnapshot = { url, maximumBytes in
                    if recovering.value, url == targetURL {
                        if mode == .oversizedFile { return .tooLarge }
                        let result = baseIO.readSnapshot(url, maximumBytes)
                        guard case .data = result else { return result }
                        recoveryReads.withValue { $0 += 1 }
                        switch mode {
                        case .unreadable:
                            return .unavailable
                        case .oversizedData:
                            return .data(Data(repeating: 0, count: ExtensionBridge.maximumRetainedBytes * 2))
                        case .emptyData:
                            return .data(Data())
                        default:
                            return result
                        }
                    }
                    return baseIO.readSnapshot(url, maximumBytes)
                }
                }
            )
            let result = await writer.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(
                result,
                mode == .exact ? .persisted : .retryablePersistenceFailure,
                "Read-back mode: \(mode)"
            )
            if [.missing, .symbolicLink, .oversizedFile].contains(mode) {
                XCTAssertEqual(recoveryReads.value, 0, "Unsafe or unbounded data must not be read")
            }
        }
    }

    @MainActor
    func testResponseAcknowledgmentRequiresCompletedExactIdentity() async throws {
        let fixture = try makeTransactionFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let pending = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(pending, .retryablePersistenceFailure)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let claimed = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(claimed, .retryablePersistenceFailure)
        let permit = try await reviewedExecution(claim)
        let prepared = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(prepared, .persisted)
        let broadcasting = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(broadcasting, .retryablePersistenceFailure)
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let wrongOrigin = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: "https://other.example", access: .worker
        )
        XCTAssertEqual(wrongOrigin, .ownershipLost)
        let identities = [
            RequestHandle(id: 2, token: handle.token, profileIdentifier: nil),
            RequestHandle(id: handle.id, token: .init(value: UUID()), profileIdentifier: nil),
            RequestHandle(id: handle.id, token: handle.token, profileIdentifier: UUID()),
        ]
        for identity in identities {
            let result = await bridge.acknowledgeResponse(
                handle: identity,
                configurationKey: fixture.request.configurationKey, access: .worker
            )
            XCTAssertEqual(result, .ownershipLost)
        }
        guard case .available(let snapshots) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected response after rejected acknowledgments") }
        XCTAssertNotNil(snapshots[handle])
    }

    func testResponseIdentityCommandsUseExactIdentityFields() throws {
        let token = UUID().uuidString.lowercased()
        for subject in ["acknowledgeResponse", "showApproval"] {
            let object: [String: Any] = [
                "id": 1,
                "workflowVersion": ExtensionBridge.workflowVersion,
                "subject": subject,
                "configurationKey": "https://wallet.example",
                "requestToken": token,
            ]
            let data = try JSONSerialization.data(withJSONObject: object)
            let request = try JSONDecoder().decode(InternalSafariRequest.self, from: data)
            let identity: InternalSafariRequest.ResponseAcknowledgmentIdentity
            switch request.command {
            case .page(.acknowledgeResponse(let value)):
                XCTAssertEqual(subject, "acknowledgeResponse")
                identity = value
            case .page(.showApproval(let value)):
                XCTAssertEqual(subject, "showApproval")
                identity = value
            default:
                return XCTFail("Expected response identity command")
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(identity.configurationKey, "https://wallet.example")
            XCTAssertEqual(identity.token.rawValue, token)
            for field in ["id", "workflowVersion", "configurationKey", "requestToken"] {
                var missing = object
                missing.removeValue(forKey: field)
                XCTAssertThrowsError(try JSONDecoder().decode(
                    InternalSafariRequest.self,
                    from: JSONSerialization.data(withJSONObject: missing)
                ))
            }
            for field in ["revisions", "executionDeadline", "payload", "reviewToken"] {
                var extra = object
                extra[field] = 1
                XCTAssertThrowsError(try JSONDecoder().decode(
                    InternalSafariRequest.self,
                    from: JSONSerialization.data(withJSONObject: extra)
                ))
            }
        }
    }

    func testRetainedByteCapacityProtectsCompletedDeduplicationWindowThenEvicts() async throws {
        let retained = try await fillCompletedByteCapacity()
        XCTAssertGreaterThan(retained.count, ExtensionBridge.maximumRetainedRequests)
        let oldest = try XCTUnwrap(retained.first)
        clock.setDate(clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL +
                ExtensionBridge.admissionDeadlineFutureSkew - 1
        ))
        let retry = try accepted(await bridge.enqueue(
            ingress: oldest.fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, oldest.handle)
        XCTAssertFalse(retry.approvalRequired)

        let lockURL = operationLockURL(oldest.handle)
        try Data().write(to: lockURL)
        let replacementFixture = try makeFixture(id: 1000, host: "replacement.example")
        guard case .rejected = await bridge.enqueue(
            ingress: replacementFixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected protected byte-capacity rejection") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        let protectedResponse = try responseJSON(await bridge.prepareResponseDelivery(
            id: oldest.handle.id,
            configurationKey: oldest.fixture.request.configurationKey,
            requestToken: oldest.handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((protectedResponse["error"] as? [String: Any])?["message"] as? String, largeResponseResult)

        clock.setDate(clock.date.addingTimeInterval(1))
        _ = try accepted(await bridge.enqueue(
            ingress: replacementFixture.ingress,
            profileIdentifier: nil
        ))
        guard case .missing = await bridge.load(handle: oldest.handle) else {
            return XCTFail("Expected eligible oldest completion eviction")
        }
        guard case .found = await bridge.load(handle: retained[1].handle) else {
            return XCTFail("Expected later completed response retention")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
        guard case .expired = await bridge.enqueue(
            ingress: oldest.fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected evicted retry to expire") }
    }

    func testRetainedByteCapacityReservesSpaceForOtherOrigins() async throws {
        let primary = try await fillCompletedByteCapacity(host: "wallet.example")
        XCTAssertGreaterThan(primary.count, ExtensionBridge.maximumRetainedRequestsPerOrigin)
        let secondary = try await fillCompletedByteCapacity(
            startingID: 100,
            host: "other.example"
        )
        XCTAssertGreaterThanOrEqual(secondary.count, 4)
        let retry = try accepted(await bridge.enqueue(
            ingress: primary[0].fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, primary[0].handle)
        XCTAssertFalse(retry.approvalRequired)

        clock.setDate(clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew
        ))
        _ = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 1001).ingress,
            profileIdentifier: nil
        ))
        guard case .missing = await bridge.load(handle: primary[0].handle) else {
            return XCTFail("Expected oldest same-origin completion eviction")
        }
        for item in secondary {
            guard case .found = await bridge.load(handle: item.handle) else {
                return XCTFail("Expected other origin's replay data to remain")
            }
        }
    }

    func testCompletedChurnRemainsByteBoundedAcrossProtectedWindows() async throws {
        let firstWave = try await fillCompletedByteCapacity()
        clock.setDate(clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew
        ))
        let secondWave = try await fillCompletedByteCapacity(startingID: 100)
        for item in firstWave {
            guard case .missing = await bridge.load(handle: item.handle) else {
                return XCTFail("Expected eligible completion eviction")
            }
            guard case .expired = await bridge.enqueue(
                ingress: item.fixture.ingress,
                profileIdentifier: nil
            ) else { return XCTFail("Expected evicted retry to expire") }
        }
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, secondWave.count)
        let data = try Data(contentsOf: defaultProfileURL)
        XCTAssertLessThanOrEqual(data.count, ExtensionBridge.maximumRetainedBytes + 64 * 1024)
        for item in secondWave {
            guard case .found(let snapshot) = await bridge.load(handle: item.handle) else {
                return XCTFail("Expected recent completion retention")
            }
            XCTAssertEqual(snapshot.phase, .responded)
        }
    }

    @MainActor
    func testCompletedEvictionNeverRemovesActiveRecords() async throws {
        let completed = try await fillCompletedByteCapacity(startingID: 10)
        clock.setDate(clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew
        ))
        let pending = try makeFixture(id: 0, host: "pending.example")
        let pendingHandle = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        )).handle
        let claimed = try makeFixture(id: 1, host: "claimed.example")
        let claimedHandle = try accepted(await bridge.enqueue(
            ingress: claimed.ingress,
            profileIdentifier: nil
        )).handle
        let claim = try approvalClaim(await bridge.claim(handle: claimedHandle))
        let prepared = try makeTransactionFixture(id: 2, host: "prepared.example")
        let preparedHandle = try accepted(await bridge.enqueue(
            ingress: prepared.ingress,
            profileIdentifier: nil
        )).handle
        let preparedClaim = try approvalClaim(await bridge.claim(handle: preparedHandle))
        let permit = try await reviewedExecution(preparedClaim)
        _ = permit.recoveryResponse
        let preparation = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(preparation, .persisted)
        _ = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 1000, host: "replacement.example").ingress,
            profileIdentifier: nil
        ))
        guard case .missing = await bridge.load(handle: completed[0].handle) else {
            return XCTFail("Expected eligible completion eviction")
        }
        guard case .found(let pendingSnapshot) = await bridge.load(handle: pendingHandle) else {
            return XCTFail("Expected pending request retention")
        }
        XCTAssertEqual(pendingSnapshot.phase, .queued)
        let repeatedClaim = await bridge.claim(handle: claimedHandle)
        XCTAssertEqual(repeatedClaim, .executing)
        guard case .found(let preparedSnapshot) = await bridge.load(handle: preparedHandle) else {
            return XCTFail("Expected prepared broadcast retention")
        }
        XCTAssertEqual(preparedSnapshot.phase, .approving)
        let release = await bridge.abandon(claim: claim)
        XCTAssertEqual(release, .persisted)
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
    }

    @MainActor
    func testAdmissionReservesSpaceForNativeBroadcastAndCompletion() async throws {
        let fixture = try makeTransactionFixture(
            id: 1000,
            host: "signing.example",
            message: "0x" + String(repeating: "ab", count: 120 * 1024)
        )
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let runtime = UUID()
        let owner = try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: runtime,
            processIdentifier: 42,
            processStartDate: clock.date,
            bundleURL: URL(fileURLWithPath: "/" + String(repeating: "a", count: 4000) + ".app"),
            marketingVersion: String(repeating: "v", count: 128),
            buildVersion: String(repeating: "b", count: 128)
        ))
        let delivered = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(in: bridge, handle: admission.handle, approvedAt: clock.date) else { return XCTFail("Expected native claim") }
        let permit = try await reviewedExecution(claim)
        _ = try await fillCompletedByteCapacity()
        let prepared = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(prepared, .persisted)
        guard case .found(let checkpoint) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected prepared native broadcast")
        }
        XCTAssertNotNil(checkpoint.nativeApproval)
        XCTAssertEqual(checkpoint.nativeDeliveryReceipt?.owner, owner)
        XCTAssertNil(checkpoint.nativeExecutionContext)
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
        XCTAssertLessThanOrEqual(
            try Data(contentsOf: defaultProfileURL).count,
            ExtensionBridge.maximumRetainedBytes + 64 * 1024
        )
    }

    func testAllActiveCapacityRejectsWithoutEviction() async throws {
        var handles = [RequestHandle]()
        for id in 0..<ExtensionBridge.maximumRequests {
            handles.append(try accepted(await bridge.enqueue(
                ingress: try makeFixture(id: id, host: "\(id).example").ingress,
                profileIdentifier: nil
            )).handle)
        }

        guard case .rejected = await bridge.enqueue(
            ingress: try makeFixture(id: 1000, host: "replacement.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected all-active rejection") }
        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected active snapshots") }
        XCTAssertEqual(Set(snapshots.keys), Set(handles))
    }

    func testPendingAndCompletedRecordsExpireAtTheirSeparateTTLs() async throws {
        let pending = try makeFixture(id: 20)
        let pendingHandle = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
        guard case .found(let expiredPending) = await bridge.load(handle: pendingHandle) else {
            return XCTFail("Expected retained pending expiry")
        }
        XCTAssertEqual(expiredPending.phase, .responded)
        let rejection = try responseJSON(await bridge.prepareResponseDelivery(
            id: pendingHandle.id,
            configurationKey: pending.request.configurationKey,
            requestToken: pendingHandle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((rejection["error"] as? [String: Any])?["code"] as? Int, 4001)
        let retry = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, pendingHandle)
        XCTAssertFalse(retry.approvalRequired)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        guard case .missing = await bridge.load(handle: pendingHandle) else {
            return XCTFail("Expected expired rejection response")
        }

        let completed = try makeFixture(id: 21)
        let completedHandle = try accepted(await bridge.enqueue(
            ingress: completed.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: completedHandle,
            resolution: immediateResolution(for: completed.request)
        )
        XCTAssertEqual(completion, .persisted)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        guard case .missing = await bridge.load(handle: completedHandle) else {
            return XCTFail("Expected expired response")
        }
    }

    func testPendingCompletionAtDeadlineRetainsUserRejection() async throws {
        let fixture = try makeFixture(id: 94)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))

        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .ownershipLost)
        let rejection = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((rejection["error"] as? [String: Any])?["code"] as? Int, 4001)
        XCTAssertNil(rejection["result"])
    }

    func testProfilesAreIndependent() async throws {
        let fixture = try makeFixture(id: 30)
        let firstProfile = UUID()
        let secondProfile = UUID()
        let first = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: firstProfile).ingress,
            profileIdentifier: firstProfile
        )).handle
        let second = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: secondProfile).ingress,
            profileIdentifier: secondProfile
        )).handle
        XCTAssertNotEqual(first, second)
        let completion = await bridge.completeImmediate(
            handle: first,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .response = await bridge.prepareResponseDelivery(
            id: first.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: first.requestToken,
            profileIdentifier: firstProfile, access: .worker
        ) else { return XCTFail("Expected first profile response") }
        guard case .pending = await bridge.prepareResponseDelivery(
            id: second.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: second.requestToken,
            profileIdentifier: secondProfile, access: .worker
        ) else { return XCTFail("Expected second profile pending") }
    }

    func testMaintenanceRetainsAuthorityEpochAfterRequestsExpire() async throws {
        let inactiveProfile = UUID()
        let fixture = try makeFixture(id: 31)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let inactiveURL = profileURL(inactiveProfile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))

        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))
    }

    func testQueueAccessDoesNotSweepExpiredInactiveProfile() async throws {
        let inactiveProfile = UUID()
        let fixture = try makeFixture(id: 35)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let inactiveURL = profileURL(inactiveProfile)
        let inactiveData = try Data(contentsOf: inactiveURL)
        let inactiveState = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: inactiveData)
        XCTAssertEqual(inactiveState.records.map(\.handle), [handle])
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        let pollingFixture = try makeFixture(id: 36)
        let pollingHandle = try accepted(await bridge.enqueue(
            ingress: pollingFixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)

        for _ in 0..<3 {
            guard case .found = await bridge.load(handle: pollingHandle) else {
                return XCTFail("Expected polled request")
            }
            guard case .pending = await bridge.prepareResponseDelivery(
                id: pollingHandle.id,
                configurationKey: pollingFixture.request.configurationKey,
                requestToken: pollingHandle.requestToken,
                profileIdentifier: nil, access: .worker
            ) else { return XCTFail("Expected pending polled response") }
        }
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected current profile listing")
        }
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)
        await bridge.performMaintenance()
        let maintainedState = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: inactiveURL)
        )
        XCTAssertTrue(maintainedState.records.isEmpty)
    }

    func testMaintenanceRetainsAlreadyEmptyAuthorityProfile() async throws {
        let inactiveProfile = UUID()
        let inactiveURL = profileURL(inactiveProfile)
        _ = try accepted(await bridge.enqueue(
            ingress: try profileFixture(makeFixture(id: 34), profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        ))
        var profile = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: inactiveURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        profile["records"] = [[String: Any]]()
        try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .binary,
            options: 0
        ).write(to: inactiveURL, options: .atomic)

        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))
    }

    func testUnavailableInactiveProfileDoesNotBlockCurrentProfile() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let inactiveProfile = UUID()
        let inactiveURL = profileURL(inactiveProfile)
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: inactiveURL, options: .atomic)
        let orphanHandle = RequestHandle(
            id: 32,
            token: .init(value: UUID()),
            profileIdentifier: inactiveProfile
        )
        let orphanLockURL = operationLockURL(orphanHandle)
        try Data().write(to: orphanLockURL)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected current profile despite corrupt inactive profile")
        }
        await bridge.performMaintenance()
        XCTAssertEqual(try Data(contentsOf: inactiveURL), corrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanLockURL.path))
    }

    func testMaintenanceCleansAllEligibleProfilesAndPreservesHeldClaims() async throws {
        var heldClaims = [ExtensionBridge.ApprovalClaim]()
        defer { heldClaims.forEach { $0.releaseUnapproved() } }
        var heldURLs = [URL]()
        var expiredURLs = [URL]()
        for index in 0..<6 {
            let identifier = UUID()
            let fixture = try makeFixture(id: 200 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: identifier).ingress, profileIdentifier: identifier
            )).handle
            if index < 2 {
                heldClaims.append(try approvalClaim(await bridge.claim(handle: handle)))
                heldURLs.append(profileURL(identifier))
            } else {
                let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
                XCTAssertEqual(completed, .persisted)
                expiredURLs.append(profileURL(identifier))
            }
        }
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        await bridge.performMaintenance()
        XCTAssertTrue(heldURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(expiredURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        for url in expiredURLs {
            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
            XCTAssertEqual((profile["records"] as? [Any])?.count, 0)
            XCTAssertNotNil(profile["authorityEpoch"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().appendingPathComponent("sweep.cursor").path))
    }

    func testMaintenanceLeavesUnrelatedOrphanOperationLock() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let handle = RequestHandle(
            id: 33,
            token: .init(value: UUID()),
            profileIdentifier: UUID()
        )
        let lockURL = operationLockURL(handle)
        try Data().write(to: lockURL)

        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
    }

    func testMaintenanceDoesNotFollowProfileSymlinks() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let inactiveURL = profileURL(UUID())
        let targetURL = rootURL.appendingPathComponent("profile-target")
        let targetData = Data("outside".utf8)
        try targetData.write(to: targetURL)
        try FileManager.default.createSymbolicLink(
            at: inactiveURL,
            withDestinationURL: targetURL
        )

        await bridge.performMaintenance()
        XCTAssertEqual(try Data(contentsOf: targetURL), targetData)
        XCTAssertNotNil(
            try? FileManager.default.destinationOfSymbolicLink(atPath: inactiveURL.path)
        )
    }

    func testDroppedClaimReturnsToPendingAndCanBeClaimedAgain() async throws {
        let fixture = try makeFixture(id: 40)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        var claim: ExtensionBridge.ApprovalClaim? = try approvalClaim(
            await bridge.claim(handle: handle)
        )
        guard case .found(let claimed) = await bridge.load(handle: handle) else {
            return XCTFail("Expected claimed snapshot")
        }
        XCTAssertEqual(claimed.phase, .approving)
        claim?.releaseUnapproved()
        claim = nil

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected recovered snapshot")
        }
        XCTAssertEqual(recovered.phase, .queued)
        _ = try approvalClaim(await observer.claim(handle: handle))
    }

    func testDroppedClaimAfterDeadlineBecomesRetainedRejection() async throws {
        let fixture = try makeFixture(id: 93)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        var claim: ExtensionBridge.ApprovalClaim? = try approvalClaim(
            await bridge.claim(handle: handle)
        )
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
        claim?.releaseUnapproved()
        claim = nil

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected recovered rejection")
        }
        XCTAssertEqual(recovered.phase, .responded)
        let response = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4001)
    }

    func testAbandonRestoresClaimedAndAdoptedRequestsAndRetainsExpiredRejections() async throws {
        for (operationIndex, adopted) in [false, true].enumerated() {
            for (expiryIndex, expires) in [false, true].enumerated() {
                let fixture = try makeFixture(id: 950 + operationIndex * 2 + expiryIndex)
                let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                if adopted { XCTAssertTrue(claim.adoptForExecution()) }
                if expires { clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL)) }
                let result = await bridge.abandon(claim: claim)
                XCTAssertEqual(result, .persisted)
                XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
                guard case .found(let abandoned) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected retained request")
                }
                XCTAssertEqual(abandoned.phase, expires ? .responded : .queued)
                if expires {
                    let response = try responseJSON(await bridge.prepareResponseDelivery(
                        id: handle.id, configurationKey: fixture.request.configurationKey,
                        requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
                    ))
                    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4001)
                } else {
                    let reclaimed = try approvalClaim(await bridge.claim(handle: handle))
                    let secondAbandon = await bridge.abandon(claim: reclaimed)
                    XCTAssertEqual(secondAbandon, .persisted)
                }
            }
        }
    }

    func testFailedAbandonRelinquishesOwnershipAndRecoversWithoutReusingClaim() async throws {
        for (nativeIndex, native) in [false, true].enumerated() {
            for (operationIndex, adopted) in [false, true].enumerated() {
                for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                    let fixture = try makeFixture(id: 960 + nativeIndex * 4 + operationIndex * 2 + failureIndex, name: "requestAccounts")
                    let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                    let claim: ExtensionBridge.ApprovalClaim
                    if native {
                        let delivered = try await recordNativeDelivery(handle: handle)
                        XCTAssertEqual(delivered, .persisted)
                        guard case .claimed(let value) = await claimDeliveredNativeExecution(
                            in: bridge, handle: handle, approvedAt: clock.date
                        ) else { return XCTFail("Expected native claim") }
                        claim = value
                    } else {
                        claim = try approvalClaim(await bridge.claim(handle: handle))
                    }
                    if adopted { XCTAssertTrue(claim.adoptForExecution()) }
                    let writes = LockedTestValue(0)
                    let failingWriter = makeBridge(clock: { [clock = clock!] in clock.date },
                        configureIO: { io in
                            let baseIO = io
                            io.replace = { data, url in
                        writes.withValue { $0 += 1 }
                        if persistsBeforeFailure { try baseIO.replace(data, url) }
                        throw Failure.injectedWrite
                    }
                        })
                    let result = await failingWriter.abandon(claim: claim)
                    XCTAssertEqual(result, .retryablePersistenceFailure)
                    let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                    XCTAssertTrue(try competingLock.tryAcquireExisting())
                    competingLock.release()
                    let repeated = await failingWriter.abandon(claim: claim)
                    XCTAssertEqual(repeated, .ownershipLost)
                    XCTAssertEqual(writes.value, 1)
                    XCTAssertFalse(claim.adoptForExecution())
                    let observer = makeBridge(clock: { [clock = clock!] in clock.date })
                    guard case .found(let recovered) = await observer.load(handle: handle) else {
                        return XCTFail("A fresh observer must recover the persisted phase")
                    }
                    XCTAssertEqual(recovered.phase, native ? .responded : .queued)
                    if native {
                        let response = try responseJSON(await observer.prepareResponseDelivery(
                            id: handle.id, configurationKey: fixture.request.configurationKey,
                            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
                        ))
                        XCTAssertEqual(NSDictionary(dictionary: response), NSDictionary(dictionary: ResponseToExtension(
                            for: fixture.request, payload: .error(.approvalInterrupted)
                        ).json(messages: .testingEnglish)))
                    } else {
                        let fresh = try approvalClaim(await observer.claim(handle: handle))
                        XCTAssertTrue(fresh.adoptForExecution())
                        let abandoned = await observer.abandon(claim: fresh)
                        XCTAssertEqual(abandoned, .persisted)
                        let rejected = await observer.reject(handle: handle)
                        XCTAssertEqual(rejected, .persisted)
                    }
                }
            }
        }
    }

    func testClaimCanBeAdoptedOnlyOnceAcrossCopies() async throws {
        let fixture = try makeFixture(id: 41)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copy = claim
        XCTAssertTrue(claim.adoptForExecution())
        XCTAssertFalse(copy.adoptForExecution())
        let abandoned = await bridge.abandon(claim: claim)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testAuthorizationRequiresAdoptionWithoutConsumingValidConsent() async throws {
        let fixture = try makeTransactionFixture(id: 60_049)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let approval = try reviewedApproval(claim)
        let unadopted = await bridge.authorize(claim: claim, approval: approval)
        XCTAssertEqual(unadopted, .ownershipLost)
        XCTAssertTrue(claim.adoptForExecution())
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval) else {
            return XCTFail("Invalid candidates must leave the valid consent usable")
        }
        let abandoned = await bridge.abandon(permit: permit)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testAuthorizeRejectsDifferentRequestWithoutConsumingEitherConsentOrClaim() async throws {
        let first = try makeTransactionFixture(id: 60_050)
        let second = try makeTransactionFixture(id: 60_051)
        let firstHandle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
        let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: nil)).handle
        let firstClaim = try approvalClaim(await bridge.claim(handle: firstHandle))
        let secondClaim = try approvalClaim(await bridge.claim(handle: secondHandle))
        XCTAssertTrue(firstClaim.adoptForExecution())
        XCTAssertTrue(secondClaim.adoptForExecution())
        let firstApproval = try reviewedApproval(firstClaim)
        let secondApproval = try reviewedApproval(secondClaim, automaticNonce: "0x1")
        let mismatched = await bridge.authorize(claim: firstClaim, approval: secondApproval)
        XCTAssertEqual(mismatched, .ownershipLost)
        guard case .authorized(let firstPermit) = await bridge.authorize(claim: firstClaim, approval: firstApproval),
              case .authorized(let secondPermit) = await bridge.authorize(claim: secondClaim, approval: secondApproval) else {
            return XCTFail("A mismatched candidate must leave both rightful authorizations usable")
        }
        let firstAbandoned = await bridge.abandon(permit: firstPermit)
        let secondAbandoned = await bridge.abandon(permit: secondPermit)
        XCTAssertEqual(firstAbandoned, .persisted)
        XCTAssertEqual(secondAbandoned, .persisted)
    }

    @MainActor
    func testUnapprovedClaimsCannotCompleteSigningOrGrantResults() async throws {
        for (index, signing) in [false, true].enumerated() {
            let fixture = signing
                ? try makeTransactionFixture(id: 76_000 + index, host: "signing-boundary.example")
                : try makeFixture(id: 76_000 + index, name: "requestAccounts", host: "grant-boundary.example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            for resolution in [ImmediateResolution.existingEthereumAccounts, .ethereumRecoveredAddress("0xsigned"), .ethereumChain("0x1")] {
                let result = await bridge.complete(claim: claim, resolution: resolution)
                XCTAssertEqual(result, .ownershipLost)
                let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertFalse(try competingLock.tryAcquireExisting())
                competingLock.release()
            }
            let authority = try await removalSnapshot(host: signing ? "signing-boundary.example" : "grant-boundary.example")
            if !signing { XCTAssertNil(authority.ethereumAccount) }
            let abandoned = await bridge.abandon(claim: claim)
            XCTAssertEqual(abandoned, .persisted)
        }
    }

    @MainActor
    func testInvalidCompletionPreservesUnapprovedClaimForValidRetry() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL)
        ))
        let fixture = try makeTransactionFixture(id: 76_002, host: "direct-completion-boundary.example")
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        for resolution in [ImmediateResolution.existingEthereumAccounts, .ethereumRecoveredAddress("0xsigned"), .ethereumChain("0x1")] {
            let completion = await ExtensionBridge(store: store).complete(claim: claim, resolution: resolution)
            XCTAssertEqual(completion, .ownershipLost)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertFalse(try competingLock.tryAcquireExisting())
            competingLock.release()
        }
        let completion = await ExtensionBridge(store: store).complete(claim: claim, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
    }

    @MainActor
    func testCanceledClaimCompletionReleasesOnlyAValidResolvedAttempt() async throws {
        for (index, valid) in [false, true].enumerated() {
            let fixture = try sameChainFixture(
                id: 76_003 + index, chainId: "0xa", address: "", host: "canceled-claim-\(index).example"
            )
            let entered = expectation(description: "Claim completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await completionBridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let pending = Task {
                await completionBridge.complete(claim: claim, resolution: .ethereumChain(valid ? "0xa" : "0x1"))
            }
            await fulfillment(of: [entered], timeout: 2)
            pending.cancel()
            gate.open()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertEqual(try competingLock.tryAcquireExisting(), valid)
            competingLock.release()
            let abandoned = await completionBridge.abandon(claim: claim)
            XCTAssertEqual(abandoned, valid ? .ownershipLost : .persisted)
            let authority = try await removalSnapshot(host: fixture.request.host)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    @MainActor
    func testAuthorizationRequiresMatchingProfileAndNativeReceipt() async throws {
        let fixture = try makeTransactionFixture(id: 76_010)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let profile = UUID()
        let foreign = try profileFixture(fixture, profileIdentifier: profile)
        let foreignHandle = try accepted(await bridge.enqueue(ingress: foreign.ingress, profileIdentifier: profile)).handle
        let foreignClaim = try approvalClaim(await bridge.claim(handle: foreignHandle))
        XCTAssertTrue(foreignClaim.adoptForExecution())
        let foreignApproval = try reviewedApproval(foreignClaim, automaticNonce: "0x1")
        let ordinaryClaim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(ordinaryClaim.adoptForExecution())
        let wrongProfile = await bridge.authorize(claim: ordinaryClaim, approval: foreignApproval)
        XCTAssertEqual(wrongProfile, .ownershipLost)
        let ordinaryAbandoned = await bridge.abandon(claim: ordinaryClaim)
        XCTAssertEqual(ordinaryAbandoned, .persisted)
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date) else { return XCTFail("Expected native claim") }
        XCTAssertTrue(claim.adoptForExecution())
        let request = claim.request
        let account = try XCTUnwrap(request.authorizedAccount)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        guard case .approval(let intent) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: claim.binding, catalog: catalog),
              case .approveTransaction(let transaction) = intent.action,
              case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected transaction review") }
        let execution = try XCTUnwrap(DappApprovalDecision.TransactionExecution(Self.preparedTransactionForStorage(transaction), reviewedNetwork: transaction.resolvedNetwork, approvedAccount: account))
        let wrongReceipt = NativeDeliveryReceipt(nativeDeliveryNonce: snapshot.nativeDeliveryNonce, owner: storedRequestNativeOwner())
        let wrongApproval = try resolvedApprovalForTesting(snapshot: snapshot, action: intent.action, decision: .transaction(execution), approvedAt: clock.date, nativeReceipt: wrongReceipt)
        let rejected = await bridge.authorize(claim: claim, approval: wrongApproval)
        XCTAssertEqual(rejected, .ownershipLost)
        let validApproval = try reviewedApproval(claim)
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: validApproval),
              case .authorized(let foreignPermit) = await bridge.authorize(claim: foreignClaim, approval: foreignApproval) else {
            return XCTFail("The rightful receipt and profile must remain authorizable")
        }
        let abandoned = await bridge.abandon(permit: permit)
        let foreignAbandoned = await bridge.abandon(permit: foreignPermit)
        XCTAssertEqual(abandoned, .persisted)
        XCTAssertEqual(foreignAbandoned, .persisted)
    }

    @MainActor
    func testRevokedChainAdditionDoesNotInsertNetwork() async throws {
        let additions = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in additions.withValue { $0 += 1 }; return .completed }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: permit.request.configurationKey, profileIdentifier: nil
        ), case .revoked = store.revoke(
            configurationKey: permit.request.configurationKey, provider: .ethereum,
            attempt: attempt(for: 77_040), expected: authority.version, profileIdentifier: nil
        ), case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected revocation between authorization and execution")
        }
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 0)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    func testChainAdditionInsertsOnceUnderAuthorityLock() async throws {
        let additions = LockedTestValue(0)
        let competingLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                XCTAssertTrue(permit.isExecuting)
                XCTAssertEqual(try? competingLock.tryAcquireExisting(), false)
                additions.withValue { $0 += 1 }
                return .completed
            }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 1)
        XCTAssertTrue(try competingLock.tryAcquireExisting())
        competingLock.release()
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x7ffffffffffffffe")
    }

    @MainActor
    func testChainAdditionRecordsSuccessAfterCancellationOrExpiryDuringInsertion() async throws {
        for cancel in [false, true] {
            let directory = rootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suite = "chain-addition-finalization.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let additions = LockedTestValue(0)
            let testClock = clock!
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory,
                dependencies: storeDependenciesForTesting(clock: { testClock.date }, completeChainAddition: { permit in
                    EthereumDappRequestProcessor.completeApprovedChainAddition(
                        permit: permit, catalogResolution: { _ in .unknown }, insertNetwork: { network in
                            let result = SharedDefaults.insertNetwork(network, to: defaults)
                            if result == .inserted {
                                additions.increment()
                                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                                else { testClock.setDate(permit.executionDeadline.addingTimeInterval(1)) }
                            }
                            return result
                        })
                }))
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected approved chain addition")
            }
            let writer = ExtensionBridge(store: store)
            let result = await Task { await writer.complete(permit: permit, result: completion) }.value
            XCTAssertEqual(result, .persisted)
            XCTAssertEqual(additions.value, 1)
            let repeated = await writer.complete(permit: permit, result: completion)
            XCTAssertEqual(repeated, .persisted)
            XCTAssertEqual(additions.value, 1)
            guard case .snapshot(let authority) = await writer.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
            ), case .response(let delivery) = await writer.prepareResponseDelivery(
                id: permit.handle.id, configurationKey: permit.request.configurationKey,
                requestToken: permit.handle.requestToken, profileIdentifier: nil, access: .worker
            ), let response = delivery.json["response"] as? [String: Any] else {
                return XCTFail("Expected committed chain addition")
            }
            XCTAssertEqual(authority.ethereumChainId, "0x7ffffffffffffffe")
            XCTAssertTrue(response["result"] is NSNull)
            XCTAssertNil(response["error"])
            XCTAssertEqual(response["approvalCommitted"] as? Bool, true)
            let archive = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
            XCTAssertEqual(try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: archive).count, 1)
        }
    }

    @MainActor
    func testGrantKeepsConsentWhenAvailabilityRecoversBeforeStoreLock() async throws {
        try await verifyGrantAfterStoreLockContention(vaultInitiallyBusy: true)
    }

    @MainActor
    func testGrantKeepsConsentWhenOnlyTheStoreLockIsBusy() async throws {
        try await verifyGrantAfterStoreLockContention(vaultInitiallyBusy: false)
    }

    @MainActor
    private func verifyGrantAfterStoreLockContention(vaultInitiallyBusy: Bool) async throws {
        let attempts = LockedTestValue(0)
        let validations = LockedTestValue(0)
        let retried = expectation(description: "Available grant retries while the store lock is held")
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                accountAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                    let attempt = attempts.increment()
                    if vaultInitiallyBusy && attempt == 1 { throw .busy }
                    if attempt == 3 { retried.fulfill() }
                    return WalletAccountAvailabilityLease(validate: { validations.increment(); return true })
                }))
        let completionBridge = ExtensionBridge(store: store)
        bridge = completionBridge
        let fixture = try makeConnectionFixture(id: 77_047, provider: .ethereum, host: "contended-grant.example")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let account = authorityTestAccount()
        let execution = try await reviewedExecution(claim, accounts: [account])
        let holder = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        XCTAssertTrue(try holder.tryAcquireExisting())
        let finished = LockedTestValue(false)
        let pending = Task {
            let result = await completionBridge.complete(permit: execution.permit, result: execution.completion)
            finished.value = true
            return result
        }
        defer { holder.release(); pending.cancel() }
        await fulfillment(of: [retried], timeout: 2)
        XCTAssertTrue(execution.permit.isExecuting)
        XCTAssertFalse(finished.value)
        XCTAssertEqual(validations.value, 0)
        holder.release()
        let result = await pending.value
        XCTAssertEqual(result, .persisted)
        XCTAssertEqual(validations.value, 1)
        XCTAssertFalse(execution.permit.isExecuting)
        guard case .snapshot(let granted) = await completionBridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected committed account grant") }
        let repeated = await completionBridge.complete(permit: execution.permit, result: execution.completion)
        XCTAssertEqual(repeated, .persisted)
        XCTAssertEqual(validations.value, 1)
        guard case .snapshot(let unchanged) = await completionBridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged repeated completion") }
        XCTAssertEqual(unchanged.version, granted.version)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual(delivery.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
    }

    @MainActor
    func testGrantDoesNotRetryProcessingOrPublicationFailureAfterCoordinationWait() async throws {
        for failRead in [true, false] {
            let attempts = LockedTestValue(0)
            let failures = LockedTestValue(0)
            let failPersistence = LockedTestValue(false)
            let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
                dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                    fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                        let baseIO = io
                        io.readSnapshot = { url, maximumBytes in
                            if failRead, failPersistence.value,
                               url.deletingLastPathComponent().lastPathComponent == "profiles-v9" {
                                failures.increment()
                                return .unavailable
                            }
                            return baseIO.readSnapshot(url, maximumBytes)
                        }
                        io.replace = { data, url in
                            if !failRead, failPersistence.value,
                               url.deletingLastPathComponent().lastPathComponent == "profiles-v9" {
                                failures.increment()
                                throw Failure.injectedWrite
                            }
                            try baseIO.replace(data, url)
                        }
                    }, accountAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                        if attempts.increment() == 1 { throw .busy }
                        failPersistence.value = true
                        return WalletAccountAvailabilityLease(validate: { true })
                    }))
            let completionBridge = ExtensionBridge(store: store)
            bridge = completionBridge
            let fixture = try makeConnectionFixture(id: failRead ? 77_048 : 77_049, provider: .ethereum,
                host: failRead ? "failed-grant-read.example" : "failed-grant-publication.example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, accounts: [authorityTestAccount()])
            let stopped = expectation(description: "Grant stops after persistence failure, read: \(failRead)")
            let finished = LockedTestValue(false)
            let pending = Task {
                let result = await completionBridge.complete(permit: execution.permit, result: execution.completion)
                finished.value = true
                stopped.fulfill()
                return result
            }
            defer { pending.cancel() }
            await fulfillment(of: [stopped], timeout: 2)
            if !finished.value { pending.cancel() }
            let result = await pending.value
            XCTAssertEqual(result, .retryablePersistenceFailure)
            XCTAssertEqual(attempts.value, 2)
            XCTAssertEqual(failures.value, 1)
            XCTAssertFalse(execution.permit.isExecuting)
        }
    }

    @MainActor
    func testChainAdditionRetriesContentionWithSameApprovalWithoutBlockingBridge() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition-contention.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let networkLockURL = rootURL.appendingPathComponent("custom-networks.lock")
        let holder = AuthorityFileLock(fileURL: networkLockURL)
        let contender = AuthorityFileLock(fileURL: networkLockURL)
        let attempts = LockedTestValue(0)
        let additions = LockedTestValue(0)
        let executionIDs = LockedTestValue([UUID]())
        let entered = expectation(description: "Approved chain addition encountered storage contention")
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                XCTAssertTrue(permit.isExecuting)
                executionIDs.withValue { $0.append(permit.executionID) }
                let attempt = attempts.increment()
                return EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: { _ in .unknown },
                    insertNetwork: { network in
                        let result = SharedDefaults.insertNetwork(network, to: defaults, crossProcessLock: contender)
                        if result == .busy, attempt == 1 { entered.fulfill() }
                        if result == .inserted { additions.increment() }
                        return result
                    }
                )
            }
        ))
        let completionBridge = ExtensionBridge(store: store)
        bridge = completionBridge
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertTrue(try holder.tryAcquire())
        let finished = LockedTestValue(false)
        let pending = Task {
            let result = await completionBridge.complete(permit: permit, result: completion)
            finished.value = true
            return result
        }
        defer { holder.release(); pending.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(permit.isExecuting)
        XCTAssertFalse(finished.value)
        XCTAssertEqual(additions.value, 0)

        var progressedBeforeRelease = true
        for pass in 0..<2 {
            if pass > 0 { try await Task.sleep(for: .milliseconds(1_100)) }
            let progressed = expectation(description: "Unrelated bridge operations progress during chain-addition contention, pass \(pass)")
            let progressFinished = LockedTestValue(false)
            let progress = Task {
                let origin = "https://unrelated-chain-addition.example"
                guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                    configurationKey: origin, profileIdentifier: nil
                ), case .revoked = await completionBridge.revoke(
                    configurationKey: origin, provider: .ethereum, attempt: attempt(for: 77_045 + pass),
                    expected: authority.version, profileIdentifier: nil
                ), case .found(let snapshot) = await completionBridge.load(handle: permit.handle) else {
                    return XCTFail("Contention must release the bridge actor and authority store lock")
                }
                XCTAssertTrue(snapshot.hasActiveExecution)
                progressFinished.value = true
                progressed.fulfill()
            }
            await fulfillment(of: [progressed], timeout: 2)
            let didProgress = progressFinished.value
            progressedBeforeRelease = progressedBeforeRelease && didProgress
            XCTAssertTrue(permit.isExecuting)
            XCTAssertFalse(finished.value)
            XCTAssertEqual(additions.value, 0)
            if !didProgress { holder.release() }
            await progress.value
            if !didProgress { break }
        }
        holder.release()
        let result = await pending.value

        XCTAssertTrue(progressedBeforeRelease)
        XCTAssertEqual(result, .persisted)
        XCTAssertGreaterThanOrEqual(attempts.value, 2)
        XCTAssertEqual(Set(executionIDs.value), [permit.executionID])
        XCTAssertEqual(additions.value, 1)
        XCTAssertFalse(permit.isExecuting)
        let repeated = await completionBridge.complete(permit: permit, result: completion)
        XCTAssertEqual(repeated, .persisted)
        XCTAssertEqual(additions.value, 1)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x7ffffffffffffffe")
        let archive = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
        let networks = try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: archive)
        XCTAssertEqual(networks.map(\.chainId), ["0x7ffffffffffffffe"])
    }

    @MainActor
    func testChainAdditionStopsRetryingContentionAfterCancellationRevocationOrExpiry() async throws {
        enum Interruption: CaseIterable { case cancellation, revocation, expiry }
        for (index, interruption) in Interruption.allCases.enumerated() {
            let directory = rootURL.appendingPathComponent("interrupted-chain-addition-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let busy = LockedTestValue(true)
            let attempts = LockedTestValue(0)
            let additions = LockedTestValue(0)
            let entered = expectation(description: "Chain addition waits before \(interruption)")
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: directory),
                completeChainAddition: { _ in
                    let attempt = attempts.increment()
                    if busy.value {
                        if attempt == 1 { entered.fulfill() }
                        return .busy
                    }
                    additions.increment()
                    return .completed
                }
            ))
            let completionBridge = ExtensionBridge(store: store)
            bridge = completionBridge
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected deferred chain addition")
            }
            let stopped = expectation(description: "Chain addition stops retrying after \(interruption)")
            let finished = LockedTestValue(false)
            let pending = Task {
                let result = await completionBridge.complete(permit: permit, result: completion)
                finished.value = true
                stopped.fulfill()
                return result
            }
            defer { busy.value = false; pending.cancel() }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(permit.isExecuting)
            switch interruption {
            case .cancellation:
                pending.cancel()
            case .revocation:
                guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                    configurationKey: permit.request.configurationKey, profileIdentifier: nil
                ), case .revoked = await completionBridge.revoke(
                    configurationKey: permit.request.configurationKey, provider: .ethereum,
                    attempt: attempt(for: 77_046), expected: authority.version, profileIdentifier: nil
                ) else { return XCTFail("Expected revocation during storage contention") }
            case .expiry:
                clock.setDate(permit.executionDeadline.addingTimeInterval(1))
            }
            await fulfillment(of: [stopped], timeout: 2)
            let stoppedBeforeRelease = finished.value
            busy.value = false
            pending.cancel()
            _ = await pending.value

            XCTAssertTrue(stoppedBeforeRelease)
            XCTAssertFalse(permit.isExecuting)
            XCTAssertEqual(additions.value, 0)
            _ = await completionBridge.complete(permit: permit, result: completion)
            XCTAssertEqual(additions.value, 0)
            guard case .snapshot(let authority) = await completionBridge.configurationSnapshot(
                configurationKey: permit.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected unchanged selected network") }
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    @MainActor
    func testChainAdditionIsNotRepeatedAfterTerminalWriteFailure() async throws {
        for writesBeforeFailing in [false, true] {
            let directory = rootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let failWrite = LockedTestValue(false)
            let failSynchronization = LockedTestValue(true)
            let additions = LockedTestValue(0)
            let publications = LockedTestValue(0)
            let store = ExtensionRequestFileStore(rootURL: directory, directoryBoundary: directory, dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: directory) { io in
                let baseIO = io
                io.replace = { data, url in
                    guard failWrite.value else {
                        return try baseIO.replace(data, url)
                    }
                    publications.withValue { $0 += 1 }
                    if writesBeforeFailing { try baseIO.replace(data, url) }
                    throw Failure.injectedWrite
                }
                io.synchronizePublishedFile = { url in
                    if failSynchronization.value { throw Failure.injectedWrite }
                    try baseIO.synchronizePublishedFile(url)
                }
            },
                completeChainAddition: { permit in
                    XCTAssertTrue(permit.isExecuting)
                    additions.withValue { $0 += 1 }
                    return .completed
                }
            ))
            let permit = try authorizeChainAddition(in: store)
            guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected approved chain addition")
            }
            failWrite.value = true
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .retryablePersistenceFailure)
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion),
                writesBeforeFailing ? .retryablePersistenceFailure : .ownershipLost)
            failSynchronization.value = false
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion),
                writesBeforeFailing ? .persisted : .ownershipLost)
            XCTAssertEqual(additions.value, 1)
            XCTAssertEqual(publications.value, 1)
        }
    }

    @MainActor
    func testUnrelatedCompletionDoesNotConsumeRightfulExecution() async throws {
        let firstFixture = try makeTransactionFixture(id: 76_050)
        let firstHandle = try accepted(await bridge.enqueue(ingress: firstFixture.ingress, profileIdentifier: nil)).handle
        let secondFixture = try makeTransactionFixture(id: 76_051)
        let secondHandle = try accepted(await bridge.enqueue(ingress: secondFixture.ingress, profileIdentifier: nil)).handle
        let first = try await reviewedExecution(approvalClaim(await bridge.claim(handle: firstHandle)))
        let second = try await reviewedExecution(approvalClaim(await bridge.claim(handle: secondHandle)), automaticNonce: "0x1")
        let mismatch = await completeReviewedExecution(first, result: second.completion, in: bridge)
        XCTAssertEqual(mismatch, .ownershipLost)
        XCTAssertTrue(first.permit.isExecuting)
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(firstHandle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        let firstResult = await completeReviewedExecution(first, in: bridge)
        let secondResult = await completeReviewedExecution(second, in: bridge)
        XCTAssertEqual(firstResult, .persisted)
        XCTAssertEqual(secondResult, .persisted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(firstHandle).path))
    }

    func testClosedUnapprovedCompletionObservesWithoutMaintenanceOrRepublication() async throws {
        for (index, writesBeforeFailing) in [false, true].enumerated() {
            let profileIdentifier = UUID()
            let fixture = try profileFixture(makeFixture(id: 76_060 + index * 3), profileIdentifier: profileIdentifier)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileIdentifier)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let expiring = try profileFixture(makeFixture(id: 76_061 + index * 3,
                admissionDeadline: clock.date.addingTimeInterval(1)), profileIdentifier: profileIdentifier)
            _ = try accepted(await bridge.enqueue(ingress: expiring.ingress, profileIdentifier: profileIdentifier))
            let abandoned = try profileFixture(makeFixture(id: 76_062 + index * 3), profileIdentifier: profileIdentifier)
            let abandonedHandle = try accepted(await bridge.enqueue(ingress: abandoned.ingress, profileIdentifier: profileIdentifier)).handle
            let abandonedClaim = try approvalClaim(await bridge.claim(handle: abandonedHandle))
            let publications = LockedTestValue(0)
            let synchronizations = LockedTestValue(0)
            let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                publications.withValue { $0 += 1 }
                if writesBeforeFailing { try baseIO.replace(data, url) }
                throw Failure.injectedWrite
            }
                    io.synchronizePublishedFile = { url in
                synchronizations.withValue { $0 += 1 }
                try baseIO.synchronizePublishedFile(url)
            }
                })
            let first = await writer.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(first, .retryablePersistenceFailure)
            abandonedClaim.releaseUnapproved()
            clock.setDate(clock.date.addingTimeInterval(2))
            let stored = try Data(contentsOf: profileURL(profileIdentifier))
            let repeated = await writer.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(repeated, writesBeforeFailing ? .persisted : .ownershipLost)
            XCTAssertEqual(publications.value, 1)
            XCTAssertEqual(synchronizations.value, writesBeforeFailing ? 1 : 0)
            XCTAssertEqual(try Data(contentsOf: profileURL(profileIdentifier)), stored)
        }
    }

    @MainActor
    func testChainAdditionCompletionValidatesCustomStorageWithoutLoadingNetworkCache() async throws {
        let scenarios: [(String?, CustomNetworkInsertionResult)] = [
            (nil, .inserted), ("https://RPC.example:443/", .matching), ("https://conflicting.example", .conflict),
        ]
        for (index, scenario) in scenarios.enumerated() {
            let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let container = rootURL.appendingPathComponent("cold-network-cache-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            let storeRoot = container.appendingPathComponent("Library/Application Support/BigWalletExtensionBridge", isDirectory: true)
            let competingLock = AuthorityFileLock(fileURL: storeRoot.appendingPathComponent("bridge-v9.lock"))
            let networkLock = AuthorityFileLock(fileURL: container.appendingPathComponent("custom-networks.lock"))
            let insertions = LockedTestValue([CustomNetworkInsertionResult]())
            var dependencies = AuthorityComposition.Dependencies()
            dependencies.clock = { [clock = clock!] in clock.date }
            dependencies.fileIO = approvalStoreIO(directoryBoundary: container)
            dependencies.customSnapshot = {
                XCTFail("Chain addition completion must not load the custom-network cache")
                return .empty
            }
            dependencies.routingCustomSnapshot = {
                XCTFail("Chain addition completion must validate storage through insertion")
                return nil
            }
            dependencies.freshCustomSnapshot = {
                XCTFail("Chain addition completion must validate storage through insertion")
                return .unavailable
            }
            dependencies.definitionResult = { _ in
                XCTFail("Chain addition completion must not consult a cached definition")
                return .unavailable
            }
            dependencies.insertNetwork = { requested in
                XCTAssertEqual(try? competingLock.tryAcquireExisting(), false)
                let result = SharedDefaults.insertNetwork(requested, to: defaults, crossProcessLock: networkLock)
                insertions.withValue { $0.append(result) }
                return result
            }
            let composition = AuthorityComposition(configuration: .init(
                catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
                storage: .init(containerURL: container), messages: .testingEnglish
            ), dependencies: dependencies)
            let store = composition.store
            bridge = composition.requests
            let permit = try authorizeChainAddition(in: store, rpcURLs: ["https://rpc.example", "https://conflicting.example"])
            guard case .addEthereumChain(let action) = permit.approval.kind,
                  case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
                return XCTFail("Expected an approved chain addition")
            }
            if let rpcURL = scenario.0 {
                var saved = action.chainToAdd
                saved.rpcUrls = [rpcURL]
                defaults.set(try JSONEncoder().encode([saved]), forKey: SharedDefaults.customEthereumNetworksKey)
            }
            let originalArchive = defaults.data(forKey: SharedDefaults.customEthereumNetworksKey)

            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
            XCTAssertEqual(insertions.value, [scenario.1])
            XCTAssertTrue(try competingLock.tryAcquireExisting())
            competingLock.release()
            let delivery = try await deliveredAuthority(permit.handle)
            if scenario.1.succeeded {
                XCTAssertTrue(delivery.response["result"] is NSNull)
                XCTAssertNil(delivery.response["error"])
                XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], action.chainToAdd.chainId)
            } else {
                let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.somethingWentWrong])
                XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
                XCTAssertNil(delivery.response["result"])
                XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
            }
            if let originalArchive {
                XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), originalArchive)
            } else {
                let data = try XCTUnwrap(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey))
                let saved = try JSONDecoder().decode([EthereumNetworkFromDapp].self, from: data)
                XCTAssertEqual(saved.map(\.chainId), [action.chainToAdd.chainId])
            }
            XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
            XCTAssertEqual(insertions.value, [scenario.1])
        }
    }

    @MainActor
    func testChainAdditionPreservesRepairGuidanceWhenStorageCorruptsAfterFinalApproval() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let saved = EthereumNetworkFromDapp(
            chainId: "0xfaf0", rpcUrls: ["https://saved.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "Saved Ether", symbol: "SETH"), chainName: "Saved Network"
        )
        let healthyArchive = try JSONEncoder().encode([saved])
        let corruptArchive = try JSONSerialization.data(withJSONObject: [
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)),
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_240)
        defaults.set(healthyArchive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("https://saved-override.example", forKey: overrideKey)
        let cache = CustomNetworkCache(loader: { SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let additions = LockedTestValue(0)
        let networkLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("custom-networks.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: resolver.catalogResolution,
                    insertNetwork: { network in
                        additions.withValue { $0 += 1 }
                        defaults.set(corruptArchive, forKey: SharedDefaults.customEthereumNetworksKey)
                        return SharedDefaults.insertNetwork(network, to: defaults, crossProcessLock: networkLock)
                    }
                )
            }
        ))
        let template = try makeFixture(id: 76_041, name: "addEthereumChain")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        guard case .snapshot(let originalAuthority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        raw["authority"] = originalAuthority.version.json
        raw["body"] = ["address": "", "chainId": "0x1", "object": [
            "chainId": "0xfaf2", "chainName": "New Network", "rpcUrls": ["https://new.example"],
            "blockExplorerUrls": [], "nativeCurrency": ["decimals": 18, "name": "New Ether", "symbol": "NETH"],
        ]]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.claim(handle: handle))
        guard case .found(let snapshot) = store.load(handle: handle) else { return XCTFail("Expected the pending addition") }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .approved(let approval) = await resolveApprovalForTesting(
            consent,
            refreshWalletCatalog: { XCTFail("Chain addition must not read wallets"); return nil },
            networkResolver: { resolver.approvalResolution(chainId: $0) }
        ), claim.adoptForExecution(),
              case .authorized(let permit) = store.authorize(claim: claim, approval: approval),
              case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected final approval while storage is healthy")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), healthyArchive)

        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)

        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://saved-override.example")
        let delivery = try await deliveredAuthority(handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.customNetworkRepairRequired])
        XCTAssertNil(delivery.response["result"])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
        guard case .snapshot(let currentAuthority) = store.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged authority") }
        XCTAssertEqual(currentAuthority.version, originalAuthority.version)
        XCTAssertEqual(currentAuthority.ethereumChainId, originalAuthority.ethereumChainId)
        XCTAssertEqual(currentAuthority.ethereumAccount, originalAuthority.ethereumAccount)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let replay = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
        let repeatedDelivery = try await deliveredAuthority(replay.handle)
        XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
    }

    @MainActor
    func testChainAdditionAcceptsMatchingNetworkDiscoveredInCorruptArchiveAfterFinalApproval() async throws {
        let suiteName = "org.lil.wallet.tests.chain-addition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaultsPreferenceStorage(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let network = EthereumNetworkFromDapp(
            chainId: "0xfaf2", rpcUrls: ["https://effective.example"], blockExplorerUrls: [],
            nativeCurrency: .init(decimals: 18, name: "New Ether", symbol: "NETH"), chainName: "New Network"
        )
        var saved = network
        saved.rpcUrls = ["https://archived.example"]
        let healthyArchive = Data("[]".utf8)
        let corruptArchive = try JSONSerialization.data(withJSONObject: [
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)),
            ["chainId": "0xfaf1", "chainName": "Incomplete"],
        ], options: [.prettyPrinted, .sortedKeys])
        let overrideKey = SharedDefaults.customEthereumNetworkNodeKey(chainId: 64_242)
        defaults.set(healthyArchive, forKey: SharedDefaults.customEthereumNetworksKey)
        defaults.set("https://effective.example", forKey: overrideKey)
        let cache = CustomNetworkCache(loader: { SharedDefaults.loadCustomNetworkSnapshotResult(from: defaults) })
        let resolver = NetworkResolver(
            catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
            customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
        )
        let additions = LockedTestValue(0)
        let networkLock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("custom-networks.lock"))
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { permit in
                EthereumDappRequestProcessor.completeApprovedChainAddition(
                    permit: permit, catalogResolution: resolver.catalogResolution,
                    insertNetwork: { requested in
                        additions.withValue { $0 += 1 }
                        defaults.set(corruptArchive, forKey: SharedDefaults.customEthereumNetworksKey)
                        let result = SharedDefaults.insertNetwork(requested, to: defaults, crossProcessLock: networkLock)
                        XCTAssertEqual(result, .matching)
                        if result.succeeded { cache.invalidate() }
                        return result
                    }
                )
            }
        ))
        let template = try makeFixture(id: 76_042, name: "addEthereumChain")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        guard case .snapshot(let originalAuthority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected original authority") }
        raw["authority"] = originalAuthority.version.json
        raw["body"] = ["address": "", "chainId": originalAuthority.ethereumChainId,
                       "object": try JSONSerialization.jsonObject(with: JSONEncoder().encode(network))]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.claim(handle: handle))
        guard case .found(let snapshot) = store.load(handle: handle) else { return XCTFail("Expected the pending addition") }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .approved(let approval) = await resolveApprovalForTesting(
            consent,
            refreshWalletCatalog: { XCTFail("Chain addition must not read wallets"); return nil },
            networkResolver: { resolver.approvalResolution(chainId: $0) }
        ), claim.adoptForExecution(),
              case .authorized(let permit) = store.authorize(claim: claim, approval: approval),
              case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected final approval while the network is missing")
        }
        XCTAssertEqual(additions.value, 0)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), healthyArchive)

        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)

        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://effective.example")
        XCTAssertEqual(resolver.rpcURL(chainId: 64_242)?.absoluteString, "https://effective.example")
        let delivery = try await deliveredAuthority(handle)
        XCTAssertTrue(delivery.response["result"] is NSNull)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
        guard case .snapshot(let currentAuthority) = store.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected the selected network") }
        XCTAssertEqual(currentAuthority.ethereumChainId, "0xfaf2")
        XCTAssertNotEqual(currentAuthority.version, originalAuthority.version)
        XCTAssertEqual(currentAuthority.ethereumAccount, originalAuthority.ethereumAccount)
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let replay = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
        let repeatedDelivery = try await deliveredAuthority(replay.handle)
        XCTAssertEqual(repeatedDelivery.response as NSDictionary, delivery.response as NSDictionary)
        XCTAssertEqual(additions.value, 1)
        XCTAssertEqual(defaults.data(forKey: SharedDefaults.customEthereumNetworksKey), corruptArchive)
        XCTAssertEqual(defaults.string(forKey: overrideKey), "https://effective.example")
    }

    @MainActor
    func testFailedChainAdditionDoesNotChangeSelectedNetwork() async throws {
        let additions = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in additions.withValue { $0 += 1 }; return .failed(.init(messageKey: .somethingWentWrong)) }
        ))
        let permit = try authorizeChainAddition(in: store)
        guard case .completed(let completion) = await requestProcessorForTesting().execute(permit: permit, signer: nil) else {
            return XCTFail("Expected deferred chain addition")
        }
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        XCTAssertEqual(additions.value, 1)
        let delivery = try await deliveredAuthority(permit.handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.somethingWentWrong])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    func testChainAdditionFailureCompletionDoesNotInsertNetwork() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL),
            completeChainAddition: { _ in XCTFail("Failed approvals must not insert networks"); return .completed }
        ))
        let permit = try authorizeChainAddition(in: store)
        XCTAssertTrue(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.failure(.internalError, permit: permit))
        XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .persisted)
        let delivery = try await deliveredAuthority(permit.handle)
        XCTAssertNotNil(delivery.response["error"])
        XCTAssertEqual((delivery.state["ethereum"] as? [String: String])?["chainId"], "0x1")
    }

    @MainActor
    private func authorizeChainAddition(
        in store: ExtensionRequestFileStore,
        rpcURLs: [String] = ["https://rpc.example"]
    ) throws -> ExtensionBridge.ApprovedExecutionPermit {
        let template = try makeFixture(id: 76_040, name: "addEthereumChain")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        guard case .snapshot(let authority) = store.configurationSnapshot(
            configurationKey: template.request.configurationKey, profileIdentifier: nil
        ) else { throw Failure.expectedValue }
        raw["authority"] = authority.version.json
        raw["body"] = ["address": "", "chainId": "0x1", "object": [
            "chainId": "0x7ffffffffffffffe", "chainName": "Test Network",
            "rpcUrls": rpcURLs, "blockExplorerUrls": [],
            "nativeCurrency": ["decimals": 18, "name": "Test Ether", "symbol": "TETH"],
        ]]
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.claim(handle: handle))
        guard case .found(let snapshot) = store.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        let approval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision, accounts: []
        )).get()
        guard claim.adoptForExecution(),
              case .authorized(let permit) = store.authorize(claim: claim, approval: approval) else {
            throw Failure.expectedValue
        }
        return permit
    }

    @MainActor
    func testSigningAuthorityGateHoldsTheCommonStoreLockAndPropagatesOperationFailure() async throws {
        let fixture = try makeTransactionFixture(id: 76_110, host: "signing-gate.example")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        let contender = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let result = try execution.permit.withCurrentAuthority {
            XCTAssertFalse(try contender.tryAcquireExisting())
            return 42
        }
        XCTAssertEqual(result, 42)
        XCTAssertThrowsError(try execution.permit.withCurrentAuthority { () throws -> Int in
            throw Failure.injectedWrite
        })
        XCTAssertTrue(try contender.tryAcquireExisting())
        contender.release()
    }

    @MainActor
    func testSigningAuthorityGateRejectsRevocationExpirationAndReleasedExecution() async throws {
        for (index, invalidation) in ["revoked", "expired", "released", "removedWallet"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_120 + index, host: "signing-gate-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            defer { execution.releaseLease() }
            XCTAssertEqual(execution.permit.withCurrentAuthority { true }, true)
            switch invalidation {
            case "revoked":
                guard case .snapshot(let current) = await bridge.configurationSnapshot(
                    configurationKey: fixture.request.configurationKey, profileIdentifier: nil
                ), case .revoked = await bridge.revoke(
                    configurationKey: fixture.request.configurationKey, provider: .ethereum,
                    attempt: attempt(for: 77_120 + index), expected: current.version, profileIdentifier: nil
                ) else { return XCTFail("Expected provider revocation") }
            case "expired":
                clock.setDate(execution.executionDeadline)
            case "removedWallet":
                let account = try XCTUnwrap(execution.request.authorizedAccount)
                try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
            default:
                execution.releaseLease()
            }
            var entered = false
            let result = execution.permit.withCurrentAuthority {
                entered = true
                return 42
            }
            XCTAssertNil(result, invalidation)
            XCTAssertFalse(entered, invalidation)
        }
    }

    @MainActor
    func testAuthorizationRejectsAbandonedExpiredAndRevokedClaims() async throws {
        for (index, invalidation) in ["abandoned", "expired", "revoked"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_020 + index, host: "boundary-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try reviewedApproval(claim)
            switch invalidation {
            case "abandoned":
                let abandoned = await bridge.abandon(claim: claim)
                XCTAssertEqual(abandoned, .persisted)
            case "expired":
                clock.setDate(claim.executionDeadline)
            default:
                guard case .snapshot(let authority) = await bridge.configurationSnapshot(configurationKey: fixture.request.configurationKey, profileIdentifier: nil),
                      case .revoked = await bridge.revoke(configurationKey: fixture.request.configurationKey, provider: .ethereum, attempt: attempt(for: 77_020 + index), expected: authority.version, profileIdentifier: nil) else { return XCTFail("Expected revocation") }
            }
            let result = await bridge.authorize(claim: claim, approval: approval)
            XCTAssertEqual(result, .ownershipLost)
            claim.releaseUnapproved()
        }
    }

    @MainActor
    func testTransferredClaimAliasesCannotReleaseOrCompleteTheirPermit() async throws {
        let fixture = try makeTransactionFixture(id: 990)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copy = claim
        let execution = try await reviewedExecution(claim)
        let abandoned = await bridge.abandon(claim: copy)
        let completion = await bridge.complete(claim: copy, resolution: .failure(.userRejected))
        XCTAssertEqual(abandoned, .ownershipLost)
        XCTAssertEqual(completion, .ownershipLost)
        XCTAssertFalse(copy.adoptForExecution())
        copy.releaseUnapproved()
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        competingLock.release()
        let completed = await completeReviewedExecution(execution)
        XCTAssertEqual(completed, .persisted)
        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(NSDictionary(dictionary: delivered), NSDictionary(dictionary: execution.response.json(messages: .testingEnglish)))
    }

    @MainActor
    func testConcurrentAuthorizationOfCopiedClaimHasOneOwner() async throws {
        let fixture = try makeTransactionFixture(id: 76_030)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let firstApproval = try reviewedApproval(claim)
        let secondApproval = try reviewedApproval(claim)
        let firstStore = makeBridge(clock: { [clock = clock!] in clock.date })
        let secondStore = makeBridge(clock: { [clock = clock!] in clock.date })
        let copiedClaim = claim
        async let firstResult = firstStore.authorize(claim: claim, approval: firstApproval)
        async let secondResult = secondStore.authorize(claim: copiedClaim, approval: secondApproval)
        let results = await [firstResult, secondResult]
        let permits = results.compactMap { result -> ExtensionBridge.ApprovedExecutionPermit? in
            guard case .authorized(let permit) = result else { return nil }
            return permit
        }
        XCTAssertEqual(permits.count, 1)
        XCTAssertEqual(results.filter { $0 == .ownershipLost }.count, 1)
        let permit = try XCTUnwrap(permits.first)
        copiedClaim.releaseUnapproved()
        let staleAbandon = await secondStore.abandon(claim: copiedClaim)
        XCTAssertEqual(staleAbandon, .ownershipLost)
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        competingLock.release()
        XCTAssertTrue(permit.consumeExecution())
        XCTAssertFalse(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
        let completed = await firstStore.complete(permit: permit, result: completion)
        XCTAssertEqual(completed, .persisted)
    }

    @MainActor
    func testAuthorizationCompetesAtomicallyWithUnapprovedTermination() async throws {
        for (index, completes) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_040 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try reviewedApproval(claim)
            let authorizer = makeBridge(clock: { [clock = clock!] in clock.date })
            let terminator = makeBridge(clock: { [clock = clock!] in clock.date })
            let copiedClaim = claim
            async let authorization = authorizer.authorize(claim: claim, approval: approval)
            async let termination = completes
                ? terminator.complete(claim: copiedClaim, resolution: .failure(.userRejected))
                : terminator.abandon(claim: copiedClaim)
            let (authorized, terminated) = await (authorization, termination)
            switch authorized {
            case .authorized(let permit):
                XCTAssertEqual(terminated, .ownershipLost)
                claim.releaseUnapproved()
                let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertFalse(try lock.tryAcquireExisting())
                lock.release()
                XCTAssertTrue(permit.consumeExecution())
                let result = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
                let completed = await authorizer.complete(permit: permit, result: result)
                XCTAssertEqual(completed, .persisted)
            case .ownershipLost:
                XCTAssertEqual(terminated, .persisted)
                XCTAssertFalse(claim.adoptForExecution())
                guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected the winning terminal state")
                }
                XCTAssertEqual(snapshot.phase, completes ? .responded : .queued)
            case .nonceConflict, .preflightExpired, .retryablePersistenceFailure:
                XCTFail("An uncontended store must produce one lifecycle winner")
            }
        }
    }

    @MainActor
    func testEthereumAuthorizationRequiresPreflightForPopupAndNativeReviews() async throws {
        for native in [false, true] {
            let fixture = try makeTransactionFixture(id: native ? 77_087 : 77_086)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, preflightDeadline: nil)
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    throw Failure.expectedValue
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision)).get()
            let result = await bridge.authorize(claim: claim, approval: approval)
            XCTAssertEqual(result, .preflightExpired)
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .persisted)
        }
    }

    @MainActor
    func testPreflightExpiringDuringNonceReservationRequiresFreshReview() async throws {
        let clock = try XCTUnwrap(self.clock)
        let fixture = try makeTransactionFixture(id: 77_080)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
            manualNonce: "0x2", preflightDeadline: clock.instant + .seconds(1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision)).get()
        let sidecar = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let writer = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(
            messages: .testingEnglish, clock: { clock.date }, monotonicClock: { clock.instant },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let base = io
                io.replace = { data, url in
                    try base.replace(data, url)
                    if url == sidecar { clock.advanceUptime(by: 1_000_000_000) }
                }
            }))
        XCTAssertEqual(writer.authorize(claim: claim, approval: approval), .preflightExpired)
        XCTAssertEqual(writer.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true), .persisted)
        guard case .found(let fresh) = writer.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(fresh.phase, .queued)
        XCTAssertEqual(fresh.requestBinding?.replacementNonce?.nonce, "0x2")
        XCTAssertFalse(consent.authorizationIsAvailable)
    }

    @MainActor
    func testExpiryDuringPrivateKeyValidationStopsSigningAndPreservesNativeReview() async throws {
        let clock = try XCTUnwrap(self.clock)
        let fixture = try makeTransactionFixture(id: 77_081)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
            manualNonce: "0x7", preflightDeadline: clock.instant + .seconds(1))
        let writer = ExtensionBridge(store: ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: .init(messages: .testingEnglish, clock: { clock.date }, monotonicClock: { clock.instant })))
        let processor = StorageExecutionProcessor(broadcasts: true)
        let sender = StorageBroadcastSender()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        defer { key.invalidate() }
        let catalog = reviewCatalogForTesting(action: consent.intent.action)
        let finalizer = NativeApprovalFinalizer(store: writer, executionEnvironment: .init(
            requestProcessor: processor, broadcaster: sender, clock: { clock.date }),
            refreshWalletCatalog: { catalog },
            makeSigningPreparation: { scope in
                makeWalletSigningPreparationForTesting(scope: scope, sign: { operation, _ in
                    operation.sign(with: key, validatingSource: { clock.advanceUptime(by: 1_000_000_000); return true })
                }, commit: .native, clock: { clock.date })
            },
            networkResolver: { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
            customDefinitionResult: { _ in .unavailable })
        let result = await finalizer.attempt(consent: consent)
        XCTAssertEqual(result, .preflightExpired)
        XCTAssertEqual(processor.calls, 1)
        XCTAssertEqual(sender.calls, 0)
        guard case .found(let restored) = await writer.load(handle: handle),
              case .queued(_, .delivered) = restored.state else { throw Failure.expectedValue }
        XCTAssertEqual(restored.nativeDeliveryReceipt, snapshot.nativeDeliveryReceipt)
        XCTAssertEqual(restored.requestBinding?.replacementNonce?.nonce, "0x7")
        XCTAssertFalse(consent.authorizationIsAvailable)
    }

    @MainActor
    func testAuthorizationRechecksDeadlineAfterProfileRead() async throws {
        let callbackClock = clock!
        let fixture = try makeTransactionFixture(id: 76_050)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try reviewedApproval(claim)
        clock.setDate(claim.executionDeadline.addingTimeInterval(-0.01))
        let reads = LockedTestValue(0)
        let expectedProfileURL = profileURL(handle.profileIdentifier)
        let authorizer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
            let result = baseIO.readSnapshot(url, maximumBytes)
            if url == expectedProfileURL {
                reads.withValue { $0 += 1 }
                callbackClock.setDate(claim.executionDeadline)
            }
            return result
        }
            })
        let authorized = await authorizer.authorize(claim: claim, approval: approval)
        XCTAssertGreaterThan(reads.value, 0)
        XCTAssertEqual(authorized, .ownershipLost)
        claim.releaseUnapproved()
        guard case .found(let recovered) = await bridge.load(handle: handle) else {
            return XCTFail("Expected expired request recovery")
        }
        XCTAssertEqual(recovered.phase, .queued)
    }

    @MainActor
    func testSigningAndPublicationRecheckDeadlineAfterProfileRead() async throws {
        for (index, boundary) in ["signing", "broadcast", "completion"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_052 + index, host: "read-deadline-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let approval = try reviewedApproval(claim)
            let deadline = claim.executionDeadline
            let callbackClock = clock!
            let expireDuringRead = LockedTestValue(false)
            let reads = LockedTestValue(0)
            let expectedProfileURL = profileURL(handle.profileIdentifier)
            let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { callbackClock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
                    let result = baseIO.readSnapshot(url, maximumBytes)
                    if expireDuringRead.value, url == expectedProfileURL {
                        reads.withValue { $0 += 1 }
                        callbackClock.setDate(deadline)
                    }
                    return result
                }
            }
            ))
            guard claim.adoptForExecution(),
                  case .authorized(let permit) = store.authorize(claim: claim, approval: approval),
                  permit.consumeExecution() else { return XCTFail("Expected approved execution") }
            defer { permit.releaseLease() }
            let broadcast: PreparedBroadcast?
            if boundary == "signing" {
                broadcast = nil
            } else {
                broadcast = try await preparedBroadcastForTesting(permit: permit, clock: { callbackClock.date })
            }
            clock.setDate(deadline.addingTimeInterval(-0.01))
            expireDuringRead.value = true
            switch boundary {
            case "signing":
                var entered = false
                let result = permit.withCurrentAuthority {
                    entered = true
                    return true
                }
                XCTAssertNil(result)
                XCTAssertFalse(entered)
            case "broadcast":
                let prepared = store.prepareBroadcast(permit: permit, broadcast: try XCTUnwrap(broadcast))
                guard case .ownershipLost = prepared else { return XCTFail("Expired execution must not checkpoint") }
            default:
                let completion = try XCTUnwrap(broadcast?.recoveryCompletion(for: permit))
                XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .ownershipLost)
            }
            XCTAssertGreaterThan(reads.value, 0, boundary)
        }
    }

    @MainActor
    func testDroppedPermitReleasesPhysicalLockDespiteRetainedClaimAliases() async throws {
        let fixture = try makeTransactionFixture(id: 76_060)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copiedClaim = claim
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try reviewedApproval(claim)
        var permit: ExtensionBridge.ApprovedExecutionPermit?
        switch await bridge.authorize(claim: claim, approval: approval) {
        case .authorized(let authorized): permit = authorized
        default: return XCTFail("Expected an approved owner")
        }
        weak let retainedPermit = permit
        XCTAssertTrue(try XCTUnwrap(permit).consumeExecution())
        permit = nil
        XCTAssertNil(retainedPermit)
        copiedClaim.releaseUnapproved()
        let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertTrue(try lock.tryAcquireExisting())
        lock.release()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected abandoned approved execution recovery")
        }
        XCTAssertEqual(recovered.phase, .queued)
        let replay = await observer.authorize(claim: copiedClaim, approval: approval)
        XCTAssertEqual(replay, .ownershipLost)
    }

    @MainActor
    func testExecutionBoundariesHoldOwnershipUntilTerminalPublication() async throws {
        for (index, boundary) in ["authorize", "checkpoint", "complete"].enumerated() {
            let fixture = try makeTransactionFixture(id: 991 + index * 2)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress, profileIdentifier: nil
            )).handle
            let sibling = try makeFixture(id: handle.id + 1, admissionDeadline: clock.date.addingTimeInterval(1))
            _ = try accepted(await bridge.enqueue(ingress: sibling.ingress, profileIdentifier: nil))
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let approval = boundary == "authorize" ? try reviewedApproval(claim) : nil
            let permit = boundary == "authorize" ? nil : try await reviewedExecution(claim)
            var authorizedPermit: ExtensionBridge.ApprovedExecutionPermit?
            clock.setDate(clock.date.addingTimeInterval(2))
            let writes = LockedTestValue(0)
            let expectedOperationURL = operationLockURL(handle)
            let expectedProfileURL = profileURL(handle.profileIdentifier)
            let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                        if url == expectedProfileURL {
                            writes.withValue { $0 += 1 }
                            let competingLock = AuthorityFileLock(fileURL: expectedOperationURL)
                            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
                            let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                            let record = try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })
                            let state = try XCTUnwrap(record["state"] as? [String: Any])
                            XCTAssertEqual(try competingLock.tryAcquireExisting(), state["completed"] != nil)
                            competingLock.release()
                        }
                        try baseIO.replace(data, url)
                    }
                })
            if boundary == "authorize" {
                XCTAssertTrue(claim.adoptForExecution())
                guard case .authorized(let value) = await writer.authorize(claim: claim, approval: try XCTUnwrap(approval)) else {
                    return XCTFail("Expected direct authorization after maintenance")
                }
                authorizedPermit = value
            } else if boundary == "checkpoint" {
                let result = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: writer)
                XCTAssertEqual(result, .persisted)
            } else {
                let result = await completeReviewedExecution(try XCTUnwrap(permit), in: writer)
                XCTAssertEqual(result, .persisted)
            }
            XCTAssertGreaterThan(writes.value, 0)
            let records = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
            let expired = try XCTUnwrap(records.first { $0["id"] as? Int == sibling.request.id })
            XCTAssertNotNil((expired["state"] as? [String: Any])?["completed"])
            let live = try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })
            let expectedPhase = boundary == "authorize" ? "claimed" : boundary == "checkpoint" ? "broadcastPrepared" : "completed"
            XCTAssertNotNil((live["state"] as? [String: Any])?[expectedPhase])
            if let authorizedPermit {
                let abandoned = await bridge.abandon(permit: authorizedPermit)
                XCTAssertEqual(abandoned, .persisted)
            } else if boundary != "complete" {
                let result = await completeReviewedExecution(try XCTUnwrap(permit), in: bridge)
                XCTAssertEqual(result, .persisted)
            }
        }
    }

    @MainActor
    func testExecutorDropsPhysicalLeaseAfterAmbiguousWritesWithoutRepeatingWork() async throws {
        for (operationIndex, broadcasts) in [false, true].enumerated() {
            for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                let fixture = try makeTransactionFixture(id: 997 + operationIndex * 2 + failureIndex)
                let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
                let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
                let approval = try consent.resolve(
                    context: approvalResolutionContextForTesting(
                        action: consent.intent.action,
                        decision: consent.decision,
                        accounts: [try XCTUnwrap(snapshot.request?.authorizedAccount).specificAccount]
                    )
                ).get()
                let processor = StorageExecutionProcessor(broadcasts: broadcasts)
                let sender = StorageBroadcastSender()
                let expectedProfileURL = profileURL(handle.profileIdentifier)
                let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                    configureIO: { io in
                        let baseIO = io
                        io.replace = { data, url in
                            guard url == expectedProfileURL else { return try baseIO.replace(data, url) }
                            if persistsBeforeFailure { try baseIO.replace(data, url) }
                            throw Failure.injectedWrite
                        }
                    })
                let executor = DurableApprovalExecutor(
                    store: writer,
                    environment: .init(
                        requestProcessor: processor,
                        broadcaster: sender,
                        clock: { [clock = clock!] in clock.date }
                    )
                )
                let signing = makeWalletSigningPreparationForTesting(scope: .init(
                    handle: claim.handle,
                    approvedAccount: try XCTUnwrap(approval.signingAccount),
                    signingDeadline: claim.executionDeadline
                ))
                let result = await executor.execute(claim: claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                    .ready(consent: consent, signing: signing)
                }, resolve: { _ in .approved(approval) })
                XCTAssertEqual(result, .finished(.retryablePersistenceFailure))
                XCTAssertEqual(processor.calls, 1)
                XCTAssertEqual(sender.calls, 0)
                let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertTrue(try competingLock.tryAcquireExisting())
                competingLock.release()
                guard case .found(let recovered) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected recovered request")
                }
                XCTAssertEqual(recovered.phase, persistsBeforeFailure ? .responded : .queued)
                if persistsBeforeFailure {
                    let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                        id: handle.id, configurationKey: fixture.request.configurationKey,
                        requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
                    ))
                    if broadcasts {
                        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
                        XCTAssertEqual(delivered as NSDictionary, expected as NSDictionary)
                    } else {
                        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, 4001)
                        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
                    }
                }
            }
        }
    }

    @MainActor
    func testOrdinaryClaimDeadlineRoundTripsAndEndsAtBroadcastCheckpoint() async throws {
        let fixture = try makeTransactionFixture(id: 989)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let firstClaim = try approvalClaim(await bridge.claim(handle: handle))
        defer { firstClaim.releaseUnapproved() }
        let claimedState = try firstStoredState("claimed")
        let approval = try XCTUnwrap(claimedState["approval"] as? [String: Any])
        let ordinary = try XCTUnwrap(approval["ordinary"] as? [String: Any])
        XCTAssertEqual(ordinary["deadline"] as? Date, firstClaim.executionDeadline)
        let claimedRecords = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(claimedRecords.first?["executionDeadline"])

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let first) = await observer.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(first.activeClaimID, firstClaim.claimID)
        let firstPermit = try await reviewedExecution(firstClaim)
        let rolledBack = await observer.abandon(permit: firstPermit.permit)
        XCTAssertEqual(rolledBack, .persisted)
        _ = try firstStoredState("pending")
        clock.setDate(clock.date.addingTimeInterval(1))
        let nextClaim = try approvalClaim(await observer.claim(handle: handle))
        defer { nextClaim.releaseUnapproved() }
        XCTAssertGreaterThan(nextClaim.executionDeadline, firstClaim.executionDeadline)
        guard case .found(let next) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(next.activeClaimID, nextClaim.claimID)
        XCTAssertNotEqual(next.activeClaimID, first.activeClaimID)
        let nextPermit = try await reviewedExecution(nextClaim)
        let checkpointed = await prepareReviewedBroadcast(nextPermit, in: observer)
        XCTAssertEqual(checkpointed, .persisted)
        guard case .found(let committed) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertNil(committed.activeClaimID)
        let broadcastState = try firstStoredState("broadcastPrepared")
        let broadcastApproval = try XCTUnwrap(broadcastState["approval"] as? [String: Any])
        let ordinaryBroadcast = try XCTUnwrap(broadcastApproval["ordinary"] as? [String: Any])
        XCTAssertTrue(ordinaryBroadcast.isEmpty)

        clock.setDate(nextClaim.executionDeadline.addingTimeInterval(1))
        let completed = await completeReviewedExecution(nextPermit, in: observer)
        XCTAssertEqual(completed, .persisted)
        let completedRecords = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(completedRecords.first?["executionDeadline"])
        _ = try firstStoredState("completed")
    }

    @MainActor
    func testExecutionWriteFailuresRecoverAccordingToThePersistedPhase()
        async throws {
        for (operationIndex, checkpointsBroadcast) in [false, true].enumerated() {
            for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                bridge = makeBridge(clock: { [clock = clock!] in clock.date })
                let fixture = try makeTransactionFixture(id: 740 + operationIndex * 2 + failureIndex)
                let handle = try accepted(await bridge.enqueue(
                    ingress: fixture.ingress,
                    profileIdentifier: nil
                )).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                let permit = try await reviewedExecution(claim)
                let failingWriter = makeBridge(
                    clock: { [clock = clock!] in clock.date },
                    configureIO: { io in
                        let baseIO = io
                        io.replace = { data, url in
                        if persistsBeforeFailure {
                            try baseIO.replace(data, url)
                        }
                        throw Failure.injectedWrite
                    }
                    }
                )
                let expectedResponse = checkpointsBroadcast
                    ? notSubmittedResponse(for: fixture.request)
                    : permit.response
                let result: ExtensionBridge.StoreMutationResult
                if checkpointsBroadcast {
                    result = await prepareReviewedBroadcast(permit, in: failingWriter)
                } else {
                    result = await completeReviewedExecution(permit, in: failingWriter)
                }
                XCTAssertEqual(result, .retryablePersistenceFailure)
                let observer = makeBridge(clock: { [clock = clock!] in clock.date })
                guard case .found(let held) = await observer.load(handle: handle) else {
                    return XCTFail("Expected retained failed execution")
                }
                XCTAssertEqual(
                    held.phase,
                    checkpointsBroadcast ? .approving : persistsBeforeFailure ? .responded : .queued
                )

                permit.releaseLease()
                let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
                guard case .found(let recovered) = await restarted.load(handle: handle) else {
                    return XCTFail("Expected recoverable persisted phase")
                }
                XCTAssertEqual(recovered.phase, persistsBeforeFailure ? .responded : .queued)
                if persistsBeforeFailure {
                    let response = try responseJSON(await restarted.prepareResponseDelivery(
                        id: handle.id,
                        configurationKey: fixture.request.configurationKey,
                        requestToken: handle.requestToken,
                        profileIdentifier: nil, access: .worker
                    ))
                    XCTAssertEqual(
                        NSDictionary(dictionary: response),
                        NSDictionary(dictionary: expectedResponse.json(messages: .testingEnglish))
                    )
                }
            }
        }
    }

    @MainActor
    func testCancellationAtPublicationBoundaryPreservesDurableOutcomes() async throws {
        enum Publication: CaseIterable { case checkpoint, signature, accountGrant }
        enum Outcome: CaseIterable { case canceledBefore, success, failedBeforeWrite, failedAfterWrite }
        var id = 140_000
        for native in [false, true] {
            for publication in Publication.allCases {
                for outcome in Outcome.allCases {
                    id += 1
                    let label = "native=\(native), \(publication), \(outcome)"
                    let host = "publication-\(id).example"
                    let account = authorityTestAccount()
                    let fixture: Fixture
                    switch publication {
                    case .checkpoint:
                        fixture = try makeTransactionFixture(id: id, host: host)
                    case .signature:
                        let transaction = try makeTransactionFixture(id: id, host: host)
                        var raw = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: transaction.ingress.canonicalData) as? [String: Any])
                        raw["name"] = "signPersonalMessage"
                        raw["body"] = [
                            "address": account.normalizedAddress, "chainId": "0x1", "object": ["data": "0x48656c6c6f"],
                        ]
                        fixture = try authorityFixture(raw)
                    case .accountGrant:
                        fixture = try makeFixture(id: id, name: "requestAccounts", host: host)
                    }
                    let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
                        .handle
                    let claim: ExtensionBridge.ApprovalClaim
                    if native {
                        let receipt = try await recordNativeDelivery(handle: handle)
                        XCTAssertEqual(receipt, .persisted, label)
                        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                            return XCTFail("Expected delivered request: \(label)")
                        }
                        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, accounts: [account])
                        guard case .claimed(let acquired) = await bridge.claimNativeExecution(consent: consent) else {
                            return XCTFail("Expected native claim: \(label)")
                        }
                        claim = acquired
                        nativeClaimConsents.withValue { $0.append((claim, consent)) }
                    } else {
                        claim = try approvalClaim(await bridge.claim(handle: handle))
                    }
                    let execution = try await reviewedExecution(claim, accounts: [account])
                    let writes = LockedTestValue(0)
                    let profileURL = defaultProfileURL
                    let writer = makeBridge(
                        clock: { [clock = clock!] in clock.date },
                        configureIO: { io in
                            let baseIO = io
                            io.replace = { data, url in
                                guard url == profileURL else { return try baseIO.replace(data, url) }
                                writes.withValue { $0 += 1 }
                                withUnsafeCurrentTask { $0?.cancel() }
                                if outcome != .failedBeforeWrite { try baseIO.replace(data, url) }
                                if outcome != .success { throw Failure.injectedWrite }
                            }
                        })
                    let operation = Task {
                        if outcome == .canceledBefore { withUnsafeCurrentTask { $0?.cancel() } }
                        if publication == .checkpoint {
                            return await prepareReviewedBroadcast(execution, in: writer)
                        }
                        return await completeReviewedExecution(execution, in: writer)
                    }
                    let result = await operation.value
                    XCTAssertTrue(operation.isCancelled, label)
                    switch outcome {
                    case .canceledBefore:
                        XCTAssertEqual(result, .ownershipLost, label)
                        XCTAssertEqual(writes.value, 0, label)
                    case .success:
                        XCTAssertEqual(result, .persisted, label)
                        XCTAssertEqual(writes.value, 1, label)
                    case .failedBeforeWrite, .failedAfterWrite:
                        XCTAssertEqual(result, .retryablePersistenceFailure, label)
                        XCTAssertEqual(writes.value, 1, label)
                    }
                    if publication == .checkpoint, outcome == .success {
                        let dispatch = try XCTUnwrap(execution.dispatch)
                        XCTAssertNotNil(dispatch.consume(), label)
                        XCTAssertNil(dispatch.consume(), label)
                    } else {
                        XCTAssertNil(execution.dispatch, label)
                    }
                    execution.releaseLease()
                    guard case .found(let recovered) = await bridge.load(handle: handle) else {
                        return XCTFail("Expected recoverable publication: \(label)")
                    }
                    let wasWritten = outcome == .success || outcome == .failedAfterWrite
                    XCTAssertEqual(recovered.phase, wasWritten || native ? .responded : .queued, label)
                    if wasWritten {
                        let response = try responseJSON(
                            await bridge.prepareResponseDelivery(
                                id: handle.id, configurationKey: fixture.request.configurationKey,
                                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
                            ))
                        let expectedResponse: ResponseToExtension
                        switch (publication, outcome) {
                        case (.checkpoint, .failedAfterWrite): expectedResponse = notSubmittedResponse(for: fixture.request)
                        case (.checkpoint, _): expectedResponse = execution.recoveryResponse
                        default: expectedResponse = execution.response
                        }
                        XCTAssertEqual(response as NSDictionary, expectedResponse.json(messages: .testingEnglish) as NSDictionary, label)
                    }
                    if publication == .accountGrant {
                        guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
                        ) else { return XCTFail("Expected retained authority: \(label)") }
                        XCTAssertEqual(authority.ethereumAccount, wasWritten ? account : nil, label)
                    }
                    if recovered.phase == .queued {
                        let freshClaim = try approvalClaim(await bridge.claim(handle: handle))
                        XCTAssertTrue(freshClaim.adoptForExecution(), label)
                        let reused = await bridge.authorize(claim: freshClaim, approval: execution.approval)
                        XCTAssertEqual(reused, .ownershipLost, label)
                        let abandoned = await bridge.abandon(claim: freshClaim)
                        XCTAssertEqual(abandoned, .persisted, label)
                    } else {
                        let terminal = await bridge.claim(handle: handle)
                        XCTAssertEqual(terminal, .responded, label)
                    }
                }
            }
        }
    }

    func testContainerStoreSynchronizesEveryCreatedAncestorAndRetriesResponseBarrier() async throws {
        let container = rootURL.standardizedFileURL
        let library = container.appendingPathComponent("Library", isDirectory: true)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        let storeRoot = support.appendingPathComponent("BigWalletExtensionBridge", isDirectory: true)
        let profiles = storeRoot.appendingPathComponent("profiles-v9", isDirectory: true)
        let expectedPaths = [profiles, storeRoot, support, library, container].map(\.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path))

        var operations = DurableProfilePersistence.Operations.live
        let openDirectory = operations.files.directories.openDirectory
        let openDirectoryAt = operations.files.directories.openDirectoryAt
        let syncDirectory = operations.syncDirectory
        let directoryPaths = LockedTestValue([Int32: String]())
        let synchronizedPaths = LockedTestValue([String]())
        let failBoundarySynchronization = LockedTestValue(false)
        operations.files.directories.openDirectory = { path in
            XCTAssertEqual(path, container.path)
            let descriptor = try openDirectory(path)
            directoryPaths.withValue { $0[descriptor] = path }
            return descriptor
        }
        operations.files.directories.openDirectoryAt = { parent, name in
            let descriptor = try openDirectoryAt(parent, name)
            let parentPath = try XCTUnwrap(directoryPaths.value[parent])
            let path = URL(fileURLWithPath: parentPath).appendingPathComponent(name).path
            directoryPaths.withValue { $0[descriptor] = path }
            return descriptor
        }
        operations.syncDirectory = { descriptor in
            let path = try XCTUnwrap(directoryPaths.value[descriptor])
            synchronizedPaths.withValue { $0.append(path) }
            if failBoundarySynchronization.value, path == container.path {
                throw Failure.injectedWrite
            }
            try syncDirectory(descriptor)
        }
        let store = ExtensionRequestFileStore(
            containerURL: container,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                fileIO: ExtensionRequestStoreFiles.IO(
                    persistence: DurableProfilePersistence(directoryBoundary: container, operations: operations)
                ))
        )
        let template = try makeFixture(id: 982)
        guard case .snapshot(let snapshot) = store.configurationSnapshot(configurationKey: template.request.configurationKey, profileIdentifier: nil) else { return XCTFail("Expected container authority") }
        XCTAssertNotNil(snapshot.version.ethereumNonceEpoch)
        let ledgerPaths = [storeRoot, support, library, container].map(\.path)
        let bootstrapSynchronizations = synchronizedPaths.value
        let expectedBootstrap = ledgerPaths + expectedPaths
        guard bootstrapSynchronizations.starts(with: expectedBootstrap) else {
            return XCTFail("Container bootstrap did not synchronize every created ancestor")
        }
        let additionalLedgerSynchronizations = Array(bootstrapSynchronizations.dropFirst(expectedBootstrap.count))
        guard !additionalLedgerSynchronizations.isEmpty,
              additionalLedgerSynchronizations.count.isMultiple(of: ledgerPaths.count) else {
            return XCTFail("Nonce journal publication omitted a container ancestor synchronization")
        }
        for offset in stride(from: 0, to: additionalLedgerSynchronizations.count, by: ledgerPaths.count) {
            XCTAssertEqual(Array(additionalLedgerSynchronizations[offset..<(offset + ledgerPaths.count)]), ledgerPaths)
        }
        synchronizedPaths.withValue { $0.removeAll() }
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        raw["authority"] = snapshot.version.json
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)

        let expectedResponse = response(for: fixture.request)
        let completion = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .persisted)
        synchronizedPaths.withValue { $0.removeAll() }
        failBoundarySynchronization.value = true
        guard case .unavailable = store.prepareResponseDelivery(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        ) else { return XCTFail("Response reads must synchronize through the container boundary") }
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)

        synchronizedPaths.withValue { $0.removeAll() }
        failBoundarySynchronization.value = false
        let recovered = try responseJSON(store.prepareResponseDelivery(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        ))
        XCTAssertEqual(recovered as NSDictionary, expectedResponse.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)
    }

    func testAmbiguousAdmissionReplayRequiresPublishedFileSynchronization() async throws {
        let fixture = try makeFixture(id: 983)
        try await assertAdmissionRetryRequiresSynchronization(
            original: fixture,
            retry: fixture,
            admissionKind: .replay
        )
    }

    func testAmbiguousManualAdmissionCoalescingRequiresPublishedFileSynchronization() async throws {
        let original = try makeManualFixture(
            id: 984,
            enqueueAttempt: attempt(for: 984),
            latestConfigurations: []
        )
        let retry = try makeManualFixture(
            id: 985,
            enqueueAttempt: attempt(for: 985),
            latestConfigurations: []
        )
        try await assertAdmissionRetryRequiresSynchronization(
            original: original,
            retry: retry,
            admissionKind: .coalesced
        )
    }

    func testAmbiguousCompletionAndResponseReadRequirePublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 974)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let expected = response(for: fixture.request)
        let failSynchronization = LockedTestValue(true)
        let synchronizedURLs = LockedTestValue([URL]())
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizedURLs.withValue { $0.append(url) }
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )

        let completion = await observer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .retryablePersistenceFailure)
        XCTAssertEqual(try firstStoredState("completed")["acknowledged"] as? Bool, false)
        XCTAssertEqual(synchronizedURLs.value, [defaultProfileURL])
        guard case .unavailable = await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ) else { return XCTFail("Visible response bytes must not bypass failed synchronization") }
        XCTAssertEqual(synchronizedURLs.value.count, 2)

        failSynchronization.value = false
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(recovered as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(synchronizedURLs.value.count, 3)
    }

    @MainActor
    func testRepeatedExecutionCommitSynchronizesWithoutRepeatingPublication()
        async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let profileIdentifier = UUID()
            let fixture = try makeTransactionFixture(id: 975 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress,
                profileIdentifier: profileIdentifier
            )).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let permit = try await reviewedExecution(claim)
            defer { permit.releaseLease() }
            let expected = checkpointsBroadcast
                ? permit.recoveryResponse
                : permit.response
            let failSynchronization = LockedTestValue(true)
            let synchronizationAttempts = LockedTestValue(0)
            let publications = LockedTestValue(0)
            let nonceWrites = LockedTestValue(0)
            let nonceSynchronizations = LockedTestValue(0)
            let expectedProfileURL = profileURL(profileIdentifier)
            let reservationsURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            let digestURL = reservationsURL.deletingPathExtension().appendingPathExtension("sha256")
            let witnessURL = reservationsURL.deletingPathExtension().appendingPathExtension("used")
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                        if url == digestURL || url == witnessURL { return try baseIO.replace(data, url) }
                        if url == reservationsURL {
                            nonceWrites.withValue { $0 += 1 }
                            return try baseIO.replace(data, url)
                        }
                        XCTAssertEqual(url, expectedProfileURL)
                        publications.withValue { $0 += 1 }
                        try data.write(to: url, options: .atomic)
                        throw Failure.injectedWrite
                    }
                    io.synchronizePublishedFile = { url in
                        if url == reservationsURL {
                            nonceSynchronizations.withValue { $0 += 1 }
                            return try baseIO.synchronizePublishedFile(url)
                        }
                        XCTAssertEqual(url, expectedProfileURL)
                        synchronizationAttempts.withValue { $0 += 1 }
                        if failSynchronization.value { throw Failure.injectedWrite }
                        try baseIO.synchronizePublishedFile(url)
                    }
                }
            )
            func commit() async -> ExtensionBridge.StoreMutationResult {
                if checkpointsBroadcast {
                    return await prepareReviewedBroadcast(permit, in: writer)
                }
                return await completeReviewedExecution(permit, in: writer)
            }

            let first = await commit()
            XCTAssertEqual(first, .retryablePersistenceFailure)
            let repeated = await commit()
            XCTAssertEqual(repeated, .retryablePersistenceFailure)
            XCTAssertEqual(synchronizationAttempts.value, 1)
            XCTAssertEqual(nonceWrites.value, 0)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertEqual(try competingLock.tryAcquireExisting(), !checkpointsBroadcast)
            competingLock.release()

            failSynchronization.value = false
            let retried = await commit()
            XCTAssertEqual(retried, .persisted)
            XCTAssertEqual(synchronizationAttempts.value, 2)
            XCTAssertEqual(publications.value, 1)
            XCTAssertEqual(nonceWrites.value, checkpointsBroadcast ? 1 : 0)
            if checkpointsBroadcast {
                clock.setDate(clock.date.addingTimeInterval(1))
                let confirmed = await commit()
                XCTAssertEqual(confirmed, .persisted)
                XCTAssertEqual(synchronizationAttempts.value, 3)
                XCTAssertEqual(nonceSynchronizations.value, 1)
                XCTAssertEqual(publications.value, 1)
                XCTAssertEqual(nonceWrites.value, 1)
            } else {
                XCTAssertTrue(try competingLock.tryAcquireExisting())
                competingLock.release()
            }
            permit.releaseLease()
            let recovered = try responseJSON(await bridge.prepareResponseDelivery(
                id: handle.id,
                configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken,
                profileIdentifier: profileIdentifier, access: .worker
            ))
            XCTAssertEqual(recovered as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        }
    }

    func testAmbiguousAndRepeatedAcknowledgmentRequirePublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 977)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completed = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completed, .persisted)
        let failSynchronization = LockedTestValue(true)
        let synchronizationAttempts = LockedTestValue(0)
        let writer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizationAttempts.withValue { $0 += 1 }
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        let first = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(first, .retryablePersistenceFailure)
        XCTAssertEqual(try firstStoredState("completed")["acknowledged"] as? Bool, true)
        let repeated = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(repeated, .retryablePersistenceFailure)
        XCTAssertEqual(synchronizationAttempts.value, 2)

        failSynchronization.value = false
        let retried = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(retried, .persisted)
        XCTAssertEqual(synchronizationAttempts.value, 3)
        guard case .available(let listed) = await writer.list(profileIdentifier: nil) else {
            return XCTFail("Expected synchronized acknowledgment to remain readable")
        }
        XCTAssertTrue(listed.isEmpty)
    }

    @MainActor
    func testFailedUnrelatedProfileMutationPreservesBroadcastRecovery()
        async throws {
        let fixture = try makeTransactionFixture(id: 978)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let other = try makeFixture(id: 979)
        let otherHandle = try accepted(await bridge.enqueue(
            ingress: other.ingress,
            profileIdentifier: nil
        )).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let permit = try await reviewedExecution(claim)
        defer { permit.releaseLease() }
        let recovery = permit.recoveryResponse
        let prepared = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(prepared, .persisted)
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { _ in throw Failure.injectedWrite }
            })
        let rejected = await failingWriter.reject(handle: otherHandle)
        XCTAssertEqual(rejected, .retryablePersistenceFailure)
        let repeatedCheckpoint = await prepareReviewedBroadcast(permit, in: failingWriter)
        XCTAssertEqual(repeatedCheckpoint, .retryablePersistenceFailure)

        permit.releaseLease()
        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        let recovered = try responseJSON(await restarted.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(recovered as NSDictionary, recovery.json(messages: .testingEnglish) as NSDictionary)
        let otherResponse = try responseJSON(await restarted.prepareResponseDelivery(
            id: otherHandle.id,
            configurationKey: other.request.configurationKey,
            requestToken: otherHandle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((otherResponse["error"] as? [String: Any])?["code"] as? Int, 4001)
    }

    @MainActor
    func testBroadcastIsNotSentWhenCheckpointPublicationCannotBeSynchronized() async throws {
        let fixture = try makeTransactionFixture(id: 980)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        let approval = try consent.resolve(
            context: approvalResolutionContextForTesting(
                action: consent.intent.action,
                decision: consent.decision,
                accounts: [try XCTUnwrap(snapshot.request?.authorizedAccount).specificAccount]
            )
        ).get()
        let expectedProfileURL = profileURL(handle.profileIdentifier)
        let synchronizationAttempts = LockedTestValue(0)
        let synchronize: @Sendable (URL) throws -> Void = { _ in
            synchronizationAttempts.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
        let writer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                    guard url == expectedProfileURL else { return try baseIO.replace(data, url) }
                    try data.write(to: url, options: .atomic)
                    try synchronize(url)
                }
                io.synchronizePublishedFile = { url in
                    if url == expectedProfileURL { try synchronize(url) }
                    else { try baseIO.synchronizePublishedFile(url) }
                }
            })
        let processor = StorageExecutionProcessor(broadcasts: true)
        let sender = StorageBroadcastSender()
        let executor = DurableApprovalExecutor(
            store: writer,
            environment: .init(
                requestProcessor: processor,
                broadcaster: sender,
                clock: { [clock = clock!] in clock.date }
            )
        )
        let signing = makeWalletSigningPreparationForTesting(scope: .init(
            handle: claim.handle,
            approvedAccount: try XCTUnwrap(approval.signingAccount),
            signingDeadline: claim.executionDeadline
        ))
        let result = await executor.execute(claim: claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
            .ready(consent: consent, signing: signing)
        }, resolve: { _ in .approved(approval) })
        XCTAssertEqual(result, .finished(.retryablePersistenceFailure))
        XCTAssertEqual(synchronizationAttempts.value, 1)
        XCTAssertEqual(processor.calls, 1)
        XCTAssertEqual(sender.calls, 0)
        let recovered = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
        XCTAssertEqual(recovered as NSDictionary, expected as NSDictionary)
    }

    func testRepeatedNativeReceiptRequiresPublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 981)
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let owner = storedRequestNativeOwner()
        let receipt = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(receipt, .persisted)
        let failSynchronization = LockedTestValue(true)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { _, _ in XCTFail("An exact native retry must not rewrite the profile") }
                io.synchronizePublishedFile = { url in
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        for expected in [ExtensionBridge.StoreMutationResult.retryablePersistenceFailure, .persisted] {
            let repeatedReceipt = await observer.recordNativeDeliveryReceipt(
                handle: admission.handle,
                nativeDeliveryNonce: admission.nativeDeliveryNonce,
                owner: owner
            )
            XCTAssertEqual(repeatedReceipt, expected)
            failSynchronization.value = false
        }
    }

    @MainActor
    func testNativePreparedResultsMayCommitAfterSigningDeadline() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let execution = try await makeExecutableNativePermit(id: 76_070 + index)
            defer { execution.permit.releaseLease() }
            let permit = execution.permit.permit
            XCTAssertTrue(permit.isSigningAuthorized)
            clock.setDate(permit.signingDeadline.addingTimeInterval(1))
            XCTAssertFalse(permit.isSigningAuthorized)
            XCTAssertTrue(permit.isExecuting)

            if checkpointsBroadcast {
                let checkpoint = await prepareReviewedBroadcast(execution.permit)
                XCTAssertEqual(checkpoint, .persisted)
                clock.setDate(permit.executionDeadline)
            }
            let completed = await completeReviewedExecution(execution.permit)
            XCTAssertEqual(completed, .persisted)
            let response = try responseJSON(await bridge.prepareResponseDelivery(
                id: execution.handle.id,
                configurationKey: execution.request.configurationKey,
                requestToken: execution.handle.requestToken,
                profileIdentifier: nil, access: .worker
            ))
            XCTAssertEqual(response as NSDictionary, execution.permit.response.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, true)
        }
    }

    @MainActor
    func testNativeAuthorizationRequiresObservationTime() async throws {
        let approvedAt = clock.date
        let fixture = try makeTransactionFixture(
            id: 76_080, admissionDeadline: approvedAt.addingTimeInterval(100)
        )
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        clock.setDate(approvedAt.addingTimeInterval(10))
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected native claim") }
        defer { claim.releaseUnapproved() }
        let observedAt = try nativeApproval(claim).context.observedAt
        let approval = try reviewedApproval(claim)
        XCTAssertTrue(claim.adoptForExecution())

        clock.setDate(observedAt.addingTimeInterval(-0.01))
        XCTAssertGreaterThan(clock.date, approval.approvedAt)
        XCTAssertTrue(claim.authority.isWithinClaimLifetime(at: clock.date))
        let rejected = await bridge.authorize(claim: claim, approval: approval)
        XCTAssertEqual(rejected, .ownershipLost)

        clock.setDate(observedAt)
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval) else {
            return XCTFail("Execution must remain eligible at its observation time")
        }
        defer { permit.releaseLease() }
        XCTAssertTrue(permit.consumeExecution())
    }

    @MainActor
    func testNativeCommitRejectsClockRollbackBeforeObservation() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            for (offsetIndex, offset) in [-0.01, 0.0].enumerated() {
                let execution = try await makeExecutableNativePermit(id: 76_090 + index * 2 + offsetIndex)
                defer { execution.permit.releaseLease() }
                guard case .native(_, let context) = execution.permit.authority else {
                    return XCTFail("Expected native execution authority")
                }
                clock.setDate(context.observedAt.addingTimeInterval(offset))
                XCTAssertEqual(execution.permit.permit.isExecuting, offset == 0)
                let result = checkpointsBroadcast
                    ? await prepareReviewedBroadcast(execution.permit)
                    : await completeReviewedExecution(execution.permit)
                XCTAssertEqual(result, offset == 0 ? .persisted : .ownershipLost)
            }
        }
    }

    @MainActor
    func testOrdinaryCommitRejectsClockRollbackBeyondClaimLifetime() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            for (offsetIndex, offset) in [-0.01, 0.0].enumerated() {
                let fixture = try makeTransactionFixture(id: 76_100 + index * 2 + offsetIndex)
                let handle = try accepted(await bridge.enqueue(
                    ingress: fixture.ingress, profileIdentifier: nil
                )).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                let execution = try await reviewedExecution(claim)
                defer { execution.releaseLease() }
                clock.setDate(claim.executionDeadline.addingTimeInterval(-ExtensionBridge.executionLifetime + offset))
                XCTAssertTrue(execution.permit.isExecuting)
                let result = checkpointsBroadcast
                    ? await prepareReviewedBroadcast(execution)
                    : await completeReviewedExecution(execution)
                XCTAssertEqual(result, offset == 0 ? .persisted : .ownershipLost)
            }
        }
    }

    @MainActor
    func testExecutionDeadlineRejectsCommitAtExactStoreBoundary()
        async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 735 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let permit = try await reviewedExecution(claim)
            let deadline = claim.executionDeadline
            clock.setDate(deadline)

            let result: ExtensionBridge.StoreMutationResult
            if checkpointsBroadcast {
                result = await prepareReviewedBroadcast(permit, in: bridge)
            } else {
                result = await completeReviewedExecution(permit, in: bridge)
            }

            XCTAssertEqual(result, .ownershipLost)
            guard case .found(let retained) = await bridge.load(
                      handle: handle
                  ) else {
                return XCTFail("Expected retained execution")
            }
            XCTAssertEqual(retained.phase, checkpointsBroadcast ? .approving : .queued)
            let rollback = await bridge.abandon(permit: permit.permit)
            XCTAssertEqual(rollback, checkpointsBroadcast ? .persisted : .ownershipLost)
        }
    }

    func testExpiredHeldClaimRetainsOwnershipButCannotComplete() async throws {
        let fixture = try makeFixture(id: 42)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL - 1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL * 2))

        guard case .found(let active) = await bridge.load(handle: handle) else {
            return XCTFail("Expected active approval")
        }
        XCTAssertEqual(active.phase, .approving)

        XCTAssertTrue(claim.adoptForExecution())
        let completion = await bridge.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .ownershipLost)
        claim.releaseUnapproved()
    }

    @MainActor
    func testHeldPreparedBroadcastDoesNotExpireUntilItsLeaseEnds() async throws {
        let fixture = try makeTransactionFixture(id: 43)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        var permit: ReviewedExecution? = try await reviewedExecution(claim)
        _ = try XCTUnwrap(permit).recoveryResponse
        let preparation = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: bridge)
        XCTAssertEqual(preparation, .persisted)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL * 2))

        guard case .pending = await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ) else { return XCTFail("Expected held prepared broadcast") }

        permit?.releaseLease()
        permit = nil

        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(
            (delivered["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
    }

    @MainActor
    func testExpiredNativeDeadlinePreventsBroadcastCheckpoint() async throws {
        let fixture = try makeTransactionFixture(id: 44)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL - 1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        var permit: ReviewedExecution? = try await reviewedExecution(claim)
        clock.setDate(clock.date.addingTimeInterval(2))
        _ = try XCTUnwrap(permit).recoveryResponse
        let preparation = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: bridge)
        XCTAssertEqual(preparation, .ownershipLost)
        guard case .pending = await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ) else { return XCTFail("Expected checkpoint ownership") }
        permit?.releaseLease()
        permit = nil
        let expired = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((expired["error"] as? [String: Any])?["code"] as? Int, 4001)
    }

    @MainActor
    func testDroppedPreparedBroadcastCompletesWithUnknownSubmissionResponse() async throws {
        let fixture = try makeTransactionFixture(id: 50)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        var claim: ExtensionBridge.ApprovalClaim? = try approvalClaim(
            await bridge.claim(handle: handle)
        )
        var permit: ReviewedExecution? = try await reviewedExecution(try XCTUnwrap(claim))
        let recovery = try XCTUnwrap(permit).recoveryResponse.json(messages: .testingEnglish)
        let preparation = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: bridge)
        XCTAssertEqual(preparation, .persisted)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let (_, poller) = unavailableLedgerPoller()
        let key = fixture.request.configurationKey
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(document))
        else { return XCTFail("The checkpoint owner can still send the transaction") }
        permit?.releaseLease()
        permit = nil
        claim = nil
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key,
                maintenance: mode, access: .document(document)) else { return XCTFail("Expected the abandoned checkpoint's unknown status") }
            XCTAssertEqual(receipt.json as NSDictionary, recovery as NSDictionary)
        }

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let delivered = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(
            (delivered["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
        XCTAssertNotNil((delivered["error"] as? [String: Any])?["data"] as? [String: String])
        let retry = try accepted(await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, handle)
        XCTAssertFalse(retry.approvalRequired)

        var altered = delivered
        var error = try XCTUnwrap(altered["error"] as? [String: Any])
        var details = try XCTUnwrap(error["data"] as? [String: Any])
        details["rpcError"] = ["code": -32_000, "message": "unverified"]
        error["data"] = details
        altered["error"] = error
        var profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
        let position = try XCTUnwrap(profile.records.firstIndex { $0.handle == handle })
        profile.records[position].complete(response: try JSONSerialization.data(withJSONObject: altered, options: [.sortedKeys]), at: clock.date)
        try ExtensionRequestProfileCodec.encode(profile).write(to: defaultProfileURL, options: .atomic)
        guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
            maintenance: .none, access: .document(document)) else { return XCTFail("Expected the journal's unknown outcome after owner exit") }
        XCTAssertEqual(receipt.json as NSDictionary, delivered as NSDictionary)
    }

    @MainActor
    func testAcceptedBroadcastRetriesLockAndProfileReadFailuresAfterExecutionDeadline() async throws {
        let fixture = try makeTransactionFixture(id: 77_050)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        guard case .ethereum(_, let expectedHash, _) = broadcast.transaction else {
            return XCTFail("Expected Ethereum broadcast")
        }
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .accepted(expectedHash)
        let dispatched = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(dispatched)
        clock.setDate(claim.executionDeadline.addingTimeInterval(1))

        let attempts = LockedTestValue(0)
        var operations = AuthorityFileLock.Operations.live
        operations.flock = { descriptor, operation in
            if operation & LOCK_EX != 0 {
                switch attempts.increment() {
                case 1: throw POSIXError(.EAGAIN)
                case 2: throw POSIXError(.EIO)
                default: break
                }
            }
            try AuthorityFileLock.Operations.live.flock(descriptor, operation)
        }
        let lock = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"), operations: operations)
        let profile = defaultProfileURL
        let profileReads = LockedTestValue(0)
        var io = ExtensionRequestStoreFiles.IO.live(directoryBoundary: rootURL)
        let read = io.readSnapshot
        io.readSnapshot = { url, limit in
            if url == profile, profileReads.increment() == 1 { return .unavailable }
            return read(url, limit)
        }
        let writer = ExtensionBridge(store: ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                crossProcessLock: lock, crossProcessLockTimeoutNanoseconds: 0, fileIO: io)))
        let completed = await writer.complete(permit: execution.permit, result: result)
        XCTAssertEqual(completed, .persisted)
        XCTAssertEqual(attempts.value, 4)
        XCTAssertGreaterThanOrEqual(profileReads.value, 2)
        XCTAssertEqual(sender.calls, 1)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual(delivery.response["result"] as? String, expectedHash)
    }

    @MainActor
    func testTerminalNonceWriteFailuresPreserveAcceptedAndRejectedBroadcastResults() async throws {
        let reservationURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let profileURL = defaultProfileURL
        for (index, scenario) in [(true, false), (true, true), (false, false), (false, true)].enumerated() {
            let (acceptedByRPC, visibleAfterFailure) = scenario
            let id = 77_060 + index * 2
            let nonce = String.hex(index, withPrefix: true)
            let fixture = try makeTransactionFixture(id: id)
            let beforeAdmission = try Data(contentsOf: profileURL)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let pending = try Data(contentsOf: profileURL)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sender = StorageBroadcastSender()
            if !acceptedByRPC { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            clock.setDate(claim.executionDeadline.addingTimeInterval(1))

            let nonceWrites = LockedTestValue(0)
            let nonceSyncs = LockedTestValue(0)
            let profileWrites = LockedTestValue(0)
            let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let base = io
                io.replace = { data, url in
                    if url == reservationURL, nonceWrites.increment() == 1 {
                        if visibleAfterFailure { try base.replace(data, url) }
                        throw Failure.injectedWrite
                    }
                    if url == profileURL { profileWrites.increment() }
                    try base.replace(data, url)
                }
                io.synchronizePublishedFile = { url in
                    if url == reservationURL { nonceSyncs.increment() }
                    try base.synchronizePublishedFile(url)
                }
            })
            let completed = await writer.complete(permit: execution.permit, result: result)
            XCTAssertEqual(completed, .persisted)
            XCTAssertEqual(nonceWrites.value, visibleAfterFailure ? 1 : 2)
            XCTAssertEqual(nonceSyncs.value, visibleAfterFailure ? 1 : 0)
            XCTAssertEqual(profileWrites.value, 1)
            let delivered = try await deliveredAuthority(handle)
            XCTAssertEqual(delivered.response as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())

            if !acceptedByRPC {
                try beforeAdmission.write(to: profileURL, options: .atomic)
                guard case .submissionRejected = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
                    return XCTFail("The rejected attempt must not receive a new handle after rollback")
                }
                try pending.write(to: profileURL, options: .atomic)
                guard case .responded = await bridge.claim(handle: handle) else {
                    return XCTFail("The rejected transfer must not return to review")
                }
                let recovered = try await deliveredAuthority(handle)
                XCTAssertEqual(recovered.response as NSDictionary, expected as NSDictionary)
            }

            let reuse = try await authorizeAutomaticNonce(nonce, id: id + 1)
            if acceptedByRPC { XCTAssertEqual(reuse, .nonceConflict) }
            else if case .authorized(let permit) = reuse { permit.releaseLease() }
            else { XCTFail("A definitive rejection should release the nonce") }
        }
    }

    @MainActor
    func testLateBroadcastOutcomeSurvivesJournalWriteFailureAfterPublishedTimeout() async throws {
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let failNextWrite = LockedTestValue(false)
        let uptime = LockedTestValue<TimeInterval>(100)
        configurationUptime = { uptime.value }
        let store = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == journal, failNextWrite.value {
                    failNextWrite.value = false
                    throw Failure.injectedWrite
                }
                try replace(data, url)
            }
        })
        bridge = ExtensionBridge(store: store)
        for (index, rejected) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 77_068 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true), in: store)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sender = StorageBroadcastSender()
            if rejected { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let late = try XCTUnwrap(sent)
            let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(execution.recovery))
            XCTAssertEqual(completed, .persisted)

            func storedRecord() throws -> ExtensionRequestProfile.Record {
                let profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
                return try XCTUnwrap(profile.records.first { $0.handle == handle })
            }
            func journalEntry() throws -> [String: Any] {
                try XCTUnwrap(nonceReservations(in: Data(contentsOf: journal)).first { $0["requestID"] as? Int == handle.id })
            }
            let original = try storedRecord()
            let timeout = try XCTUnwrap(original.state.responseData)
            let timeoutDigest = Data(SHA256.hash(data: timeout))
            XCTAssertNil(original.pendingEthereumSettlement)
            uptime.value += 30
            let receivedAt = uptime.value
            failNextWrite.value = true
            await dispatch.settleLateResult(late)
            let saved = try storedRecord()
            XCTAssertEqual(saved.pendingEthereumSettlement?.protectedAtUptime, receivedAt)
            XCTAssertEqual(saved.pendingEthereumSettlement?.settlement.unknownResponseDigest, timeoutDigest)
            XCTAssertEqual(saved.state.responseData, timeout)
            XCTAssertEqual(try journalEntry()["phase"] as? String, "retained")

            uptime.value += 10
            await bridge.performMaintenance(profileIdentifier: nil)
            let entry = try journalEntry()
            XCTAssertEqual(entry["phase"] as? String, rejected ? "rejected" : "accepted")
            XCTAssertEqual(entry["protectedAtUptime"] as? TimeInterval, receivedAt)
            XCTAssertEqual(entry["unknownResponseDigest"] as? Data, timeoutDigest)
            let reconciled = try storedRecord()
            XCTAssertNil(reconciled.pendingEthereumSettlement)
            XCTAssertEqual(reconciled.state.responseData, timeout)
            XCTAssertEqual(sender.calls, 1)
        }
    }

    private func pollerForMissingTransfer(_ bridge: ExtensionBridge) -> ResponseDeliveryPoller {
        ResponseDeliveryPoller(
            authorize: { await bridge.authorizeResponseAccess(handle: $0, configurationKey: $1, access: $2) },
            responseStatus: { await bridge.responseStatus(handle: $0, configurationKey: $1, access: $2) },
            maintain: { _, _, _, _ in XCTFail("A missing profile record must not open an approval"); return .unavailable },
            prepareDelivery: { _, _, _ in XCTFail("The profile has no response to deliver"); return .unavailable },
            recoverMissing: { await bridge.recoverMissingEthereumResponse(handle: $0, configurationKey: $1, access: $2) })
    }

    @MainActor
    func testJournalOnlyPollRetiresSettledOutcomeWhenBothRecoveryClocksExpire() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let outcomes: [BroadcastResult?] = [nil, .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))),
            .submissionUnknown(.ethereum(.transport))]
        for (index, outcome) in outcomes.enumerated() {
            let fixture = try makeTransactionFixture(id: 78_890 + index)
            guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
            let beforeAdmission = try Data(contentsOf: defaultProfileURL)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = outcome
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let completed = await completeReviewedExecution(execution, result: result)
            XCTAssertEqual(completed, .persisted)
            try beforeAdmission.write(to: defaultProfileURL, options: .atomic)

            let deadline = ExtensionRequestStoreFiles.responseRecoveryDeadline(fixture.request.admissionDeadline)
            let expiryUptime = uptime.value + ExtensionBridge.responseExpiry
            func poll() async -> ExtensionBridge.ResponseReadResult {
                await pollerForMissingTransfer(bridge).poll(handle: handle, configurationKey: fixture.request.configurationKey,
                    maintenance: .interactive, access: .document(document))
            }
            clock.setDate(deadline)
            uptime.value = expiryUptime - 1
            guard case .response = await poll() else { return XCTFail("Wall time alone must not expire the receipt") }
            clock.setDate(deadline.addingTimeInterval(-1))
            uptime.value = expiryUptime
            guard case .response = await poll() else { return XCTFail("Uptime alone must not expire the receipt") }
            clock.setDate(deadline)
            guard case .missing = await poll() else { return XCTFail("A missing-record poll must enforce receipt expiry") }
            bridge = makeNonceReservationBridge(uptime: uptime)
            clock.setDate(deadline.addingTimeInterval(-1))
            guard case .missing = await poll() else { return XCTFail("A clock rewind must not recover a retired receipt") }
            XCTAssertEqual(sender.calls, 1)
        }
    }

    @MainActor
    func testBroadcastOutcomeSurvivesCompletionAfterRollbackBeforeAdmission() async throws {
        for (index, scenario) in [(false, false), (true, false), (true, true)].enumerated() {
            let (rejected, missingDirectory) = scenario
            let profileID = UUID()
            let fixture = try makeTransactionFixture(id: 77_602 + index, profileIdentifier: profileID)
            let url = profileURL(profileID)
            let beforeAdmission = try Data(contentsOf: url)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileID)).handle
            let admitted = try Data(contentsOf: url)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            if rejected { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)

            try beforeAdmission.write(to: url, options: .atomic)
            let directory = url.deletingLastPathComponent()
            let backup = rootURL.appendingPathComponent("profile-backup")
            if missingDirectory { try FileManager.default.moveItem(at: directory, to: backup) }
            guard case .finished(.ownershipLost) = removalStore().attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("A rolled-back admission has no request to complete")
            }
            if missingDirectory {
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
                try FileManager.default.moveItem(at: backup, to: directory)
            }
            XCTAssertEqual(try Data(contentsOf: url), beforeAdmission)
            guard case .missing = await bridge.load(handle: handle) else { return XCTFail("Unexpected admission") }
            let poller = pollerForMissingTransfer(makeBridge(clock: { [clock = clock!] in clock.date }))
            let key = fixture.request.configurationKey
            guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
            let original = NativeRequestContext.ResponseAccess.document(document)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .response(let delivery) = await poller.poll(handle: handle, configurationKey: key,
                    maintenance: mode, access: original) else {
                    return XCTFail("The acknowledged transfer must deliver its saved outcome after restart")
                }
                XCTAssertEqual(delivery["response"] as? NSDictionary, expected as NSDictionary)
            }
            let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
                documentID: document.documentID, documentSession: attempt(for: 77_699))
            let wrongToken = RequestHandle(id: handle.id, token: .init(value: UUID()), profileIdentifier: profileID)
            let wrongProfile = RequestHandle(id: handle.id, token: handle.token, profileIdentifier: UUID())
            for (candidate, origin, access) in [(wrongToken, key, original), (wrongProfile, key, original),
                                                (handle, "https://other.example", original), (handle, key, .document(foreign))] {
                guard case .missing = await poller.poll(handle: candidate, configurationKey: origin, maintenance: .interactive, access: access)
                else { return XCTFail("Journal recovery must require the original handle, origin, and document") }
            }
            XCTAssertEqual(try Data(contentsOf: url), beforeAdmission)
            switch (rejected, await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileID)) {
            case (true, .submissionRejected), (false, .submissionUnknown): break
            default: return XCTFail("The broadcast must not recreate the missing admission")
            }

            let corrupt = Data([0xff])
            try corrupt.write(to: url, options: .atomic)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key,
                    maintenance: mode, access: original) else { return XCTFail("Expected the verified journal receipt") }
                XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
            }
            for (origin, access) in [(key, NativeRequestContext.ResponseAccess.document(foreign)),
                                     ("https://other.example", original), (key, .worker)] {
                guard case .unavailable = await poller.poll(handle: handle, configurationKey: origin, maintenance: .interactive, access: access)
                else { return XCTFail("Only the originating document can recover the receipt") }
            }
            XCTAssertEqual(try Data(contentsOf: url), corrupt)
            try FileManager.default.removeItem(at: url)
            if !rejected {
                let lock = rootURL.appendingPathComponent("bridge-v9.lock")
                try FileManager.default.removeItem(at: directory)
                try FileManager.default.removeItem(at: lock)
                for mode in [ResponseMaintenance.none, .interactive] {
                    guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: original)
                    else { return XCTFail("A surviving journal must keep the document polling until the store lock returns") }
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
                await bridge.performMaintenance(profileIdentifier: profileID)
            }
            guard case .response(let recovered) = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, access: original),
                  case .snapshot(let fresh) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: profileID) else {
                return XCTFail("Journal delivery must survive loss of the entire profile file")
            }
            XCTAssertNotEqual(fresh.version.context, fixture.ingress.authority.context)
            XCTAssertEqual(recovered["state"] as? NSDictionary, fresh.json as NSDictionary)
            XCTAssertEqual(recovered["response"] as? NSDictionary, expected as NSDictionary)

            try admitted.write(to: url, options: .atomic)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    func testCheckpointedEthereumCompletionRetriesWhileTheStoreRootIsMissing() async throws {
        let container = try XCTUnwrap(rootURL)
        rootURL = container.appendingPathComponent("bridge", isDirectory: true)
        defer { rootURL = container }
        let writer = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: container, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }, fileIO: approvalStoreIO(directoryBoundary: container)))
        bridge = ExtensionBridge(store: writer)
        let fixture = try makeTransactionFixture(id: 77_675)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let dispatch = try XCTUnwrap(execution.dispatch)
        guard case .ethereum(_, let hash, _) = broadcast.transaction else { throw Failure.expectedValue }
        let backup = container.appendingPathComponent("saved-bridge")
        try FileManager.default.moveItem(at: rootURL, to: backup)
        let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
        let result = try XCTUnwrap(sent)
        guard case .retry = writer.attemptCompletion(permit: execution.permit, result: result) else {
            return XCTFail("Keep the definitive RPC result while its checkpoint is inaccessible")
        }
        let poller = pollerForMissingTransfer(bridge)
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
            maintenance: .none, access: .document(document)) else { return XCTFail("The live broadcaster still owns this transfer") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.path))
        guard case .available(let requests) = await bridge.listRecoveryRequests(profileIdentifier: nil), requests.isEmpty else {
            return XCTFail("Recovery should find an empty replacement store")
        }
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .unavailable = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
                maintenance: mode, access: .document(document)) else { return XCTFail("Keep polling while the original broadcast is live") }
        }
        try FileManager.default.removeItem(at: rootURL)
        try FileManager.default.moveItem(at: backup, to: rootURL)
        let completed = await completeReviewedExecution(execution, result: result)
        XCTAssertEqual(completed, .persisted)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual(delivery.response["result"] as? String, hash)
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let entry = try XCTUnwrap(try nonceReservations(in: Data(contentsOf: journal)).first { $0["requestID"] as? Int == handle.id })
        XCTAssertEqual(entry["phase"] as? String, "accepted")
        XCTAssertEqual(entry["transactionHash"] as? Data, try XCTUnwrap(WalletEncoding.hexData(hash)))
        XCTAssertEqual(sender.calls, 1)
        XCTAssertNil(dispatch.consume())
    }

    private func unavailableLedgerPoller() -> (ExtensionRequestFileStore, ResponseDeliveryPoller) {
        let writer = removalStore { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                url.lastPathComponent == "wallet-authority-revocations.state" ? .unavailable : read(url, limit)
            }
        }
        let poller = ResponseDeliveryPoller(
            authorize: { writer.authorizeResponseAccess(handle: $0, configurationKey: $1, access: $2) },
            responseStatus: { writer.responseStatus(handle: $0, configurationKey: $1, access: $2) },
            maintain: { _, _, _, _ in .unavailable },
            prepareDelivery: { writer.prepareResponseDelivery(handle: $0, configurationKey: $1, access: $2) },
            recoverMissing: { writer.recoverMissingEthereumResponse(handle: $0, configurationKey: $1, access: $2) })
        return (writer, poller)
    }

    private func maintenancePoller(_ store: ExtensionRequestFileStore? = nil) -> ResponseDeliveryPoller {
        let store = store ?? removalStore()
        return ResponseDeliveryPoller(
            authorize: { store.authorizeResponseAccess(handle: $0, configurationKey: $1, access: $2) },
            responseStatus: { store.responseStatus(handle: $0, configurationKey: $1, access: $2) },
            maintain: { handle, key, _, access in
                store.performMaintenance(profileIdentifier: handle.profileIdentifier)
                return store.responseStatus(handle: handle, configurationKey: key, access: access)
            },
            prepareDelivery: { store.prepareResponseDelivery(handle: $0, configurationKey: $1, access: $2) },
            recoverMissing: { store.recoverMissingEthereumResponse(handle: $0, configurationKey: $1, access: $2) })
    }

    @MainActor
    private func assertUnknownReceiptAfterProfileRestore(
        execution: ReviewedExecution, document: NativeRequestContext.DocumentIdentity, checkpoint: Data, pending: Data,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (_, poller) = unavailableLedgerPoller()
        let unknown = EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: execution.request)
        for (profile, expected) in [(checkpoint, execution.recoveryResponse), (pending, unknown)] {
            try profile.write(to: profileURL(execution.handle.profileIdentifier), options: .atomic)
            let error = try XCTUnwrap(expected.json(messages: .testingEnglish)["error"] as? NSDictionary, file: file, line: line)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: execution.handle,
                    configurationKey: execution.request.configurationKey, maintenance: mode, access: .document(document))
                else { return XCTFail("The original document should receive the recovered unknown status", file: file, line: line) }
                XCTAssertEqual(receipt.json["error"] as? NSDictionary, error, file: file, line: line)
            }
        }
    }

    @MainActor
    func testExitedBroadcasterDeliversHashWhenJournalCannotRecordRetention() async throws {
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let marker = journal.deletingPathExtension().appendingPathExtension("sha256")
        let failWrites = LockedTestValue(false)
        let failSync = LockedTestValue(false)
        let failures = LockedTestValue(0)
        let store = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if failWrites.value, url == journal || (url == marker && data.count == SHA256.Digest.byteCount) {
                    _ = failures.increment()
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try replace(data, url)
            }
            let synchronize = io.synchronizePublishedFile
            io.synchronizePublishedFile = { url in
                if url == journal, failSync.value { throw Failure.injectedWrite }
                try synchronize(url)
            }
        })
        bridge = ExtensionBridge(store: store)
        let fixture = try makeTransactionFixture(id: 77_719)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        XCTAssertNotNil(sent)
        let expected = execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary
        let poller = maintenancePoller(store)
        let key = fixture.request.configurationKey
        let access = NativeRequestContext.ResponseAccess.document(document)
        failWrites.value = true
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: access)
        else { return XCTFail("A live broadcaster can still settle the request") }
        execution.releaseLease()
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_718))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(foreign))
        else { return XCTFail("Only the originating document can recover the hash") }
        for mode in [ResponseMaintenance.none, .interactive] {
            switch await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: access) {
            case .journalReceipt(let receipt): XCTAssertEqual(receipt.json as NSDictionary, expected)
            case .response(let delivery): XCTAssertEqual(delivery["response"] as? NSDictionary, expected)
            default: return XCTFail("A failed retention write must still deliver the verified hash")
            }
        }
        XCTAssertGreaterThan(failures.value, 0)
        failSync.value = true
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: access)
        else { return XCTFail("Recovery needs a synchronized checkpoint") }
        failSync.value = false
        if case .claimed = await bridge.claim(handle: handle) { return XCTFail("The broadcast must not reopen for approval") }
        switch try await authorizeAutomaticNonce("0x0", id: 77_720) {
        case .nonceConflict, .retryablePersistenceFailure: break
        default: return XCTFail("The nonce must stay reserved")
        }
        func phase() throws -> String? {
            try nonceReservations(in: Data(contentsOf: journal)).first { $0["requestID"] as? Int == handle.id }?["phase"] as? String
        }
        XCTAssertEqual(try phase(), "broadcasting")
        failWrites.value = false
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(try phase(), "retained")
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testJournalPollRejectsUnsentCheckpointOnlyAfterOwnerExit() async throws {
        let fixture = try makeTransactionFixture(id: 77_706)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let profileURL = defaultProfileURL
        let writer = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                if url == profileURL { throw Failure.injectedWrite }
            }
        })
        let prepared = prepareReviewedBroadcast(execution, in: writer)
        XCTAssertEqual(prepared, .retryablePersistenceFailure)
        XCTAssertNil(execution.dispatch)
        _ = try firstStoredState("broadcastPrepared")

        let key = fixture.request.configurationKey
        let (_, poller) = unavailableLedgerPoller()
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(document))
        else { return XCTFail("A live owner can still finish checkpointing") }
        execution.releaseLease()
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_705))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(foreign))
        else { return XCTFail("Only the originating document may recover this checkpoint") }
        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: .document(document))
            else { return XCTFail("Expected a durable not-submitted receipt") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        }
        guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("The unsent attempt must stay closed") }
        guard case .authorized(let next) = try await authorizeAutomaticNonce("0x0", id: 77_707) else {
            return XCTFail("The unsent transaction's nonce should be available")
        }
        next.releaseLease()
    }

    @MainActor
    func testJournalPollRecoversBroadcastAfterRollbackToPendingOrClaimed() async throws {
        let fixture = try makeTransactionFixture(id: 77_708)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let pending = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let claimed = try Data(contentsOf: defaultProfileURL)
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        XCTAssertNotNil(sent)
        try claimed.write(to: defaultProfileURL, options: .atomic)
        let (_, poller) = unavailableLedgerPoller()
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(document))
        else { return XCTFail("The live owner may still publish the RPC result") }
        execution.releaseLease()
        let healthy = maintenancePoller()
        for profile in [claimed, pending] {
            try profile.write(to: defaultProfileURL, options: .atomic)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: .document(document))
                else { return XCTFail("The originating document should recover the journal's broadcast hash") }
                XCTAssertEqual(receipt.json as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            }
            guard case .journalReceipt(let receipt) = await healthy.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(document)),
                  case .response(let delivery) = await healthy.poll(handle: handle, configurationKey: key, maintenance: .interactive, access: .document(document))
            else { return XCTFail("Maintenance should persist the receipt that the document already observed") }
            XCTAssertEqual(delivery["response"] as? NSDictionary, receipt.json as NSDictionary)
        }
        guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("A rolled-back broadcast must stay closed") }
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testJournalPollEndsWhenMatchedCheckpointReceiptExpires() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_709)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let pending = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let checkpoint = try Data(contentsOf: defaultProfileURL)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)
        let settled = try Data(contentsOf: defaultProfileURL)
        try checkpoint.write(to: defaultProfileURL, options: .atomic)

        let (_, poller) = unavailableLedgerPoller()
        func poll(_ mode: ResponseMaintenance) async -> ExtensionBridge.ResponseReadResult {
            await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: mode, access: .document(document))
        }
        let expiry = ExtensionRequestStoreFiles.responseRecoveryDeadline(fixture.request.admissionDeadline)
        clock.setDate(expiry)
        uptime.value += ExtensionBridge.responseExpiry - 1
        guard case .journalReceipt = await poll(.none) else { return XCTFail("The receipt is still within its uptime window") }
        uptime.value += 1
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .missing = await poll(mode) else { return XCTFail("A verified expired receipt should end polling") }
        }

        try settled.write(to: defaultProfileURL, options: .atomic)
        await bridge.performMaintenance(profileIdentifier: nil)
        let journalURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journalURL)).isEmpty)
        let healthyPoller = maintenancePoller()
        func interactivePoll() async -> ExtensionBridge.ResponseReadResult {
            await healthyPoller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .interactive, access: .document(document))
        }
        for restored in [pending, checkpoint] {
            try restored.write(to: defaultProfileURL, options: .atomic)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .missing = await poll(mode) else { return XCTFail("A restored row must not reopen polling after pruning") }
            }
            guard case .missing = await interactivePoll() else { return XCTFail("Healthy maintenance must honor the original receipt deadline") }
        }

        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-1))
        let fresh = try makeTransactionFixture(id: 77_710, admissionDeadline: fixture.request.admissionDeadline)
        XCTAssertNotEqual(fresh.ingress.authority.ethereumNonceEpoch, fixture.ingress.authority.ethereumNonceEpoch)
        let next = try accepted(await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil)).handle
        guard case .document(let nextDocument) = fresh.ingress.responseOwner,
              case .pending = await poller.poll(handle: next, configurationKey: fresh.request.configurationKey,
                  maintenance: .none, access: .document(nextDocument)) else { return XCTFail("A newer issuance with the same deadline must remain pending") }
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-120))
        try await assertUnknownReceiptAfterProfileRestore(execution: execution, document: document, checkpoint: checkpoint, pending: pending)
        try checkpoint.write(to: defaultProfileURL, options: .atomic)
        guard case .response(let recovered) = await interactivePoll() else { return XCTFail("The restored checkpoint should be recoverable before expiry") }
        XCTAssertEqual(recovered["response"] as? NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
        clock.setDate(expiry.addingTimeInterval(-1))
        guard case .response = await interactivePoll(), case .journalReceipt = await poll(.none)
        else { return XCTFail("The restored receipt must remain available until its original cutoff") }
        clock.setDate(expiry)
        guard case .missing = await poll(.none) else { return XCTFail("The cutoff must hold even when maintenance is unavailable") }
        guard case .missing = await interactivePoll() else { return XCTFail("Recovery just before expiry must not extend the receipt lifetime") }
        try checkpoint.write(to: defaultProfileURL, options: .atomic)
        guard case .missing = await poll(.none) else { return XCTFail("The retired issuance must still cover the old checkpoint") }
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testMaintenancePreservesBothRetentionClocksForSurvivingJournalReceipts() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let outcomes: [BroadcastResult?] = [nil, .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))),
            .submissionUnknown(.ethereum(.transport))]
        for (index, outcome) in outcomes.enumerated() {
            let fixture = try makeTransactionFixture(id: 77_711 + index)
            guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let checkpoint = try Data(contentsOf: defaultProfileURL)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = outcome
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            let completed = await completeReviewedExecution(execution, result: result)
            XCTAssertEqual(completed, .persisted)
            try checkpoint.write(to: defaultProfileURL, options: .atomic)

            let poller = maintenancePoller()
            func poll(_ mode: ResponseMaintenance) async -> ExtensionBridge.ResponseReadResult {
                await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: mode, access: .document(document))
            }
            func checkReceipt() async {
                switch await poll(.interactive) {
                case .response(let delivery): XCTAssertEqual(delivery["response"] as? NSDictionary, expected as NSDictionary)
                case .journalReceipt(let receipt): XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
                default: XCTFail("Both clocks are required to retire the receipt")
                }
            }
            let expiry = ExtensionRequestStoreFiles.responseRecoveryDeadline(fixture.request.admissionDeadline)
            let reboot = index == 2
            let expiryUptime = (reboot ? 0 : uptime.value) + ExtensionBridge.responseExpiry
            clock.setDate(expiry)
            uptime.value = reboot ? 2 : expiryUptime - 1
            await checkReceipt()
            let recovered = try Data(contentsOf: defaultProfileURL)
            clock.setDate(expiry.addingTimeInterval(-1))
            uptime.value = expiryUptime
            await checkReceipt()

            clock.setDate(expiry)
            let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journal)).contains { $0["requestID"] as? Int == handle.id })
            for restored in [checkpoint, recovered] {
                try restored.write(to: defaultProfileURL, options: .atomic)
                guard case .missing = await poll(.interactive), case .missing = await poll(.none)
                else { return XCTFail("Restoring the request must not extend its journal receipt lifetime") }
            }
            clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-1))
            switch await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) {
            case .unauthorized, .submissionUnknown, .submissionRejected, .accepted(_, false, _, .replay, _): break
            default: XCTFail("A clock rewind must not reapprove an expired broadcast")
            }
            XCTAssertEqual(sender.calls, 1)
        }
    }

    @MainActor
    func testAmbiguousRPCResultSurvivesFailedProfileCompletionAsHashOnlyReceipt() async throws {
        let fixture = try makeTransactionFixture(id: 77_665)
        let key = fixture.request.configurationKey
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .submissionUnknown(.ethereum(.rpc(.serverError(-32_000, "already known"))))
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)
        let profileURL = defaultProfileURL
        let writer = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == profileURL { throw CocoaError(.fileWriteOutOfSpace) }
                try replace(data, url)
            }
        })
        guard case .finished(.retryablePersistenceFailure) = writer.attemptCompletion(permit: execution.permit, result: result)
        else { return XCTFail("Expected the terminal profile write to fail") }
        let canonical = execution.recoveryResponse.json(messages: .testingEnglish)
        let (_, poller) = unavailableLedgerPoller()
        for recovered in [false, true] {
            if recovered { await bridge.performMaintenance(profileIdentifier: nil) }
            let profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: profileURL))
            let record = try XCTUnwrap(profile.records.first { $0.handle == handle })
            if recovered {
                guard case .completed = record.state else { throw Failure.expectedValue }
            } else {
                guard case .broadcastPrepared = record.state else { throw Failure.expectedValue }
            }
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key,
                    maintenance: mode, access: .document(document)) else { return XCTFail("Expected a verified unknown status") }
                XCTAssertEqual(receipt.json as NSDictionary, canonical as NSDictionary)
            }
        }
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testReadableCheckpointDeliversJournalReceiptWhileRevocationLedgerIsUnavailable() async throws {
        let fixture = try makeTransactionFixture(id: 77_679)
        let key = fixture.request.configurationKey
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let access = NativeRequestContext.ResponseAccess.document(document)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let checkpoint = try Data(contentsOf: defaultProfileURL)
        let (writer, poller) = unavailableLedgerPoller()
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: access)
        else { return XCTFail("An in-flight broadcast has no receipt yet") }
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sender = StorageBroadcastSender()
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)
        guard case .retry = writer.attemptCompletion(permit: execution.permit, result: result) else { throw Failure.expectedValue }
        let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: access)
            else { return XCTFail("The journal contains the original document's verified receipt") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        }
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_678))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(foreign)),
              case .missing = await poller.poll(handle: handle, configurationKey: "https://other.example", maintenance: .none, access: access),
              case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .worker)
        else { return XCTFail("Only the originating document may recover this receipt") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), checkpoint)
        XCTAssertEqual(sender.calls, 1)
        execution.releaseLease()
    }

    @MainActor
    func testCompletedTransferKeepsStoredReceiptWhenRevocationLedgerBecomesUnavailable() async throws {
        let (_, poller) = unavailableLedgerPoller()
        let largeRejection = BroadcastResult.rejected(.ethereum(.rpc(.serverError(-32_000, String(repeating: "x", count: 5_000)))))
        let shortRejection = BroadcastResult.rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender"))))
        let unknown = BroadcastResult.submissionUnknown(.ethereum(.rpc(.serverError(-32_000, "already known", dataJSON: #"{"reason":"in pool"}"#))))
        let scenarios: [(BroadcastResult?, Bool)] = [(nil, false), (largeRejection, false), (nil, true),
                                                     (largeRejection, true), (shortRejection, false), (unknown, false)]
        for (index, scenario) in scenarios.enumerated() {
            let (outcome, timedOut) = scenario
            let fixture = try makeTransactionFixture(id: 77_685 + index)
            guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = outcome
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let actual = try XCTUnwrap(sent)
            let published = timedOut ? try XCTUnwrap(execution.recovery) : actual
            let completed = await completeReviewedExecution(execution, result: published)
            XCTAssertEqual(completed, .persisted)
            if timedOut { await dispatch.settleLateResult(actual) }

            let expected = try XCTUnwrap(published.response(for: execution.permit)).json(messages: .testingEnglish)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
                    maintenance: mode, access: .document(document)) else { return XCTFail("Expected the original document's stored response") }
                XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
            }
            XCTAssertEqual(sender.calls, 1)
            let timeout = try XCTUnwrap(execution.recovery?.response(for: execution.permit)).json(messages: .testingEnglish)
            let retained: Bool
            if case .submissionUnknown? = outcome { retained = true } else { retained = false }
            func checkAltered(_ mismatched: [String: Any], hashOnly: Bool = false) async throws {
                let original = try Data(contentsOf: defaultProfileURL)
                var profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: original)
                let position = try XCTUnwrap(profile.records.firstIndex { $0.handle == handle })
                profile.records[position].complete(response: try JSONSerialization.data(withJSONObject: mismatched, options: [.sortedKeys]), at: clock.date)
                try ExtensionRequestProfileCodec.encode(profile).write(to: defaultProfileURL, options: .atomic)
                let result = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
                                               maintenance: .none, access: .document(document))
                try original.write(to: defaultProfileURL, options: .atomic)
                if hashOnly {
                    guard case .journalReceipt(let receipt) = result else { return XCTFail("Expected the journal's unknown status") }
                    XCTAssertEqual(receipt.json as NSDictionary, timeout as NSDictionary)
                } else {
                    guard case .unavailable = result else { return XCTFail("A mismatched stored response must be withheld") }
                }
            }
            var altered = expected
            let wrongHash = "0x" + String(repeating: "ab", count: 32)
            if var error = expected["error"] as? [String: Any] {
                error["message"] = "Altered receipt"
                altered["error"] = error
                try await checkAltered(altered, hashOnly: retained)
            }
            if timedOut { continue }
            try await checkAltered(timeout, hashOnly: retained)
            switch outcome {
            case nil:
                altered["result"] = wrongHash
                try await checkAltered(altered)
            case .rejected?:
                var error = try XCTUnwrap(expected["error"] as? [String: Any])
                error["message"] = String(repeating: "y", count: 5_000)
                altered["error"] = error
                try await checkAltered(altered)
            case .submissionUnknown?:
                var error = try XCTUnwrap(expected["error"] as? [String: Any])
                var context = try XCTUnwrap(error["data"] as? [String: Any])
                let rpcError = try XCTUnwrap(context["rpcError"] as? [String: Any])
                XCTAssertEqual(rpcError["message"] as? String, "already known")
                for field in ["message", "data"] {
                    var changed = rpcError
                    changed[field] = "altered"
                    context["rpcError"] = changed
                    error["data"] = context
                    altered["error"] = error
                    try await checkAltered(altered, hashOnly: true)
                }
                context["rpcError"] = rpcError
                for badHash: Any? in [wrongHash, nil, 42] {
                    context["transactionHash"] = badHash
                    error["data"] = context
                    altered["error"] = error
                    try await checkAltered(altered)
                }
            default: throw Failure.expectedValue
            }
        }
    }

    @MainActor
    func testUnsafeProfilesDirectoryStillSettlesOnlyTheVerifiedBroadcast() async throws {
        let files = FileManager.default
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let lock = rootURL.appendingPathComponent("bridge-v9.lock")
        for (index, linked) in [false, true].enumerated() {
            let id = 77_680 + index * 2
            let fixture = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            if linked { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)

            let unrelated = try makeTransactionFixture(id: id + 1)
            let other = try accepted(await bridge.enqueue(ingress: unrelated.ingress, profileIdentifier: nil)).handle
            let otherClaim = try approvalClaim(await bridge.claim(handle: other))
            let abandoned = try await reviewedExecution(otherClaim, automaticNonce: String.hex(index + 10, withPrefix: true))
            let otherCheckpoint = await prepareReviewedBroadcast(abandoned)
            XCTAssertEqual(otherCheckpoint, .persisted)
            abandoned.releaseLease()

            let directory = URL(fileURLWithPath: defaultProfileURL.deletingLastPathComponent().path, isDirectory: false)
            let backup = rootURL.appendingPathComponent("saved-profiles")
            try files.moveItem(at: directory, to: backup)
            if linked { try files.createSymbolicLink(at: directory, withDestinationURL: backup) }
            else { try Data([0x42]).write(to: directory) }
            let damagedJournal = LockedTestValue(true)
            let journalReads = LockedTestValue(0)
            let writer = removalStore(configureIO: { io in
                let base = io
                io.readSnapshot = { url, limit in
                    if url.deletingLastPathComponent().path == directory.path { XCTFail("Read through unsafe profiles directory"); return .unsafe }
                    if url == journal {
                        journalReads.increment()
                        if damagedJournal.value { return .data(Data([0xff])) }
                    }
                    return base.readSnapshot(url, limit)
                }
                io.replace = { data, url in
                    guard !damagedJournal.value, url.deletingLastPathComponent().path != directory.path else {
                        XCTFail("Unexpected write while settling without a profile"); throw Failure.injectedWrite
                    }
                    try base.replace(data, url)
                }
                io.synchronizePublishedFile = { url in
                    guard url.deletingLastPathComponent().path != directory.path else {
                        XCTFail("Synchronized through unsafe profiles directory"); throw Failure.injectedWrite
                    }
                    try base.synchronizePublishedFile(url)
                }
            })

            let savedLock = rootURL.appendingPathComponent("saved-store-lock")
            try files.moveItem(at: lock, to: savedLock)
            guard case .retry = writer.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("Expected a retry without the lock") }
            XCTAssertEqual(journalReads.value, 0)
            try files.moveItem(at: savedLock, to: lock)
            guard case .retry = writer.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("Expected a retry with an unreadable journal") }
            XCTAssertGreaterThan(journalReads.value, 0)
            damagedJournal.value = false
            guard case .retry = writer.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("The profile is still unavailable") }
            let rows = try nonceReservations(in: Data(contentsOf: journal))
            XCTAssertEqual(rows.first { $0["requestID"] as? Int == id }?["phase"] as? String, linked ? "rejected" : "accepted")
            XCTAssertEqual(rows.first { $0["requestID"] as? Int == other.id }?["phase"] as? String, "broadcasting")
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            guard case .document(let document) = fixture.ingress.responseOwner,
                  case .journalReceipt(let receipt) = await pollerForMissingTransfer(ExtensionBridge(store: writer)).poll(
                    handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .interactive, access: .document(document))
            else { return XCTFail("Expected a receipt without accessing the unsafe profile directory") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
            execution.releaseLease()
            try files.removeItem(at: directory)
            try files.moveItem(at: backup, to: directory)
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
        }
    }

    @MainActor
    func testDefinitiveRejectionInTerminalProfileReleasesNonceAcrossProfiles() async throws {
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, retainBeforeReuse) in [false, true].enumerated() {
            let profileID = UUID()
            let id = 77_610 + index * 2
            let fixture = try makeTransactionFixture(id: id, profileIdentifier: profileID)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileID)).handle
            let url = profileURL(profileID)
            let admitted = try Data(contentsOf: url)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let nonce = String.hex(index, withPrefix: true)
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "insufficient funds"))))
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let failedWrites = LockedTestValue(0)
            let writer = removalStore(configureIO: { io in
                let replace = io.replace
                io.replace = { data, url in
                    if url == journal { failedWrites.increment(); throw Failure.injectedWrite }
                    try replace(data, url)
                }
            })
            guard case .finished(.persisted) = writer.attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("The definitive rejection must be saved in the request profile")
            }
            XCTAssertGreaterThan(failedWrites.value, 0)
            let terminal = try Data(contentsOf: url)
            if retainBeforeReuse {
                try admitted.write(to: url, options: .atomic)
                await bridge.performMaintenance(profileIdentifier: UUID())
                let reservations = try nonceReservations(in: Data(contentsOf: journal))
                let entry = try XCTUnwrap(reservations.first { $0["requestID"] as? Int == id })
                XCTAssertEqual(entry["phase"] as? String, "retained")
                try terminal.write(to: url, options: .atomic)
            }

            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .authorized(let permit) = try await authorizeAutomaticNonce(nonce, id: id + 1) else {
                return XCTFail("A durable rejection must free the automatic nonce for another profile")
            }
            XCTAssertNotEqual(permit.handle.profileIdentifier, profileID)
            permit.releaseLease()
            let delivery = try await deliveredAuthority(handle)
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            XCTAssertEqual(delivery.response as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    private func rejectWithUnavailableNonceJournal(id: Int) async throws -> (Fixture, RequestHandle, ExtensionBridge) {
        let fixture = try makeTransactionFixture(id: id)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x7")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "insufficient funds"))))
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)

        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: configurationUptime, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == journal { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })
        let completed = await completeReviewedExecution(execution, result: result, in: writer)
        XCTAssertEqual(completed, .persisted)
        XCTAssertEqual(sender.calls, 1)
        return (fixture, handle, writer)
    }

    @MainActor
    func testProfileOnlyRejectionSurvivesBytePressureAndExpiryUntilTheNonceJournalRecovers() async throws {
        let (fixture, handle, writer) = try await rejectWithUnavailableNonceJournal(id: 77_790)
        bridge = writer
        let retained = try await fillCompletedByteCapacity(startingID: 78_000, host: fixture.request.host)
        let oldest = try XCTUnwrap(retained.first)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew))
        _ = try accepted(await bridge.enqueue(ingress: makeFixture(id: 77_792, host: fixture.request.host).ingress, profileIdentifier: nil))
        guard case .missing = await bridge.load(handle: oldest.handle),
              case .found = await bridge.load(handle: handle) else {
            return XCTFail("Admission must evict an ordinary response before the outstanding settlement")
        }
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry + 1))
        await bridge.performMaintenance(profileIdentifier: nil)
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        XCTAssertTrue(records.contains { $0["id"] as? Int == handle.id })
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let retainedNonce = try XCTUnwrap(try nonceReservations(in: Data(contentsOf: journal))
            .first { $0["requestID"] as? Int == handle.id })
        XCTAssertEqual(retainedNonce["phase"] as? String, "broadcasting")
        let alias = rootURL.appendingPathComponent("ethereum-owner-" + operationLockURL(handle).lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path),
                      "Failed journal maintenance removed the alternate lock name for the original broadcast")

        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        let authorization = try await authorizeAutomaticNonce("0x7", id: 77_791)
        guard case .authorized(let permit) = authorization else {
            return XCTFail("An expired response must preserve the definitive rejection until nonce reuse is safe; received \(authorization)")
        }
        permit.releaseLease()
        await bridge.performMaintenance(profileIdentifier: nil)
        guard case .missing = await bridge.load(handle: handle) else {
            return XCTFail("The expired response should be evicted after the rejection reaches the journal")
        }
    }

    @MainActor
    func testProfileOnlySettlementSurvivesJournalRebuildUntilBothRecoveryClocksExpire() async throws {
        let initialUptime: TimeInterval = 100
        let uptime = LockedTestValue(initialUptime)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let (fixture, handle, writer) = try await rejectWithUnavailableNonceJournal(id: 77_794)
        bridge = writer
        let retained = try await fillCompletedByteCapacity(startingID: 78_000, host: fixture.request.host)
        let oldest = try XCTUnwrap(retained.first)

        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        try Data([0xff]).write(to: journal)
        bridge = makeNonceReservationBridge(uptime: uptime)
        await bridge.performMaintenance(profileIdentifier: nil)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        uptime.value += horizon
        clock.setDate(clock.date.addingTimeInterval(horizon))
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journal)).isEmpty)

        _ = try accepted(await bridge.enqueue(ingress: makeFixture(id: 77_795, host: fixture.request.host).ingress, profileIdentifier: nil))
        guard case .missing = await bridge.load(handle: oldest.handle) else { return XCTFail("Expected capacity eviction") }
        let delivery = try await deliveredAuthority(handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, "insufficient funds")

        let expiry = ExtensionRequestStoreFiles.responseRecoveryDeadline(fixture.request.admissionDeadline)
        clock.setDate(expiry)
        uptime.value = initialUptime + ExtensionBridge.responseExpiry - 1
        guard case .found = await bridge.load(handle: handle) else { return XCTFail("Wall time alone retired the receipt") }
        clock.setDate(expiry.addingTimeInterval(-1))
        uptime.value += 1
        guard case .found = await bridge.load(handle: handle) else { return XCTFail("Uptime alone retired the receipt") }
        clock.setDate(expiry)
        guard case .missing = await bridge.load(handle: handle) else { return XCTFail("The expired receipt remains") }
    }

    @MainActor
    func testRestoredSettlementReceiptExpiresAfterItsJournalEntryWasPruned() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let (fixture, handle, _) = try await rejectWithUnavailableNonceJournal(id: 77_793)
        let savedReceipt = try Data(contentsOf: defaultProfileURL)
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        XCTAssertNotNil(records.first?["pendingEthereumSettlement"])
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        await bridge.performMaintenance(profileIdentifier: nil)
        let settled = try nonceReservations(in: Data(contentsOf: journal))
        XCTAssertEqual(settled.first?["phase"] as? String, "rejected")

        let expiry = fixture.request.admissionDeadline.addingTimeInterval(ExtensionBridge.responseExpiry)
        uptime.value += expiry.timeIntervalSince(clock.date)
        clock.setDate(expiry)
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journal)).isEmpty)
        guard case .snapshot(let pruned) = await bridge.configurationSnapshot(configurationKey: fixture.request.configurationKey, profileIdentifier: nil)
        else { throw Failure.expectedValue }
        XCTAssertEqual(pruned.version.ethereumNonceEpoch, fixture.ingress.authority.ethereumNonceEpoch)
        try savedReceipt.write(to: defaultProfileURL, options: .atomic)
        guard case .missing = await bridge.load(handle: handle) else {
            return XCTFail("The current prune watermark must retire an expired, restored receipt")
        }

        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-1))
        guard case .snapshot(let rotated) = await bridge.configurationSnapshot(configurationKey: fixture.request.configurationKey, profileIdentifier: nil)
        else { throw Failure.expectedValue }
        XCTAssertNotEqual(rotated.version.ethereumNonceEpoch, fixture.ingress.authority.ethereumNonceEpoch)
        bridge = makeNonceReservationBridge(uptime: uptime)
        try savedReceipt.write(to: defaultProfileURL, options: .atomic)
        clock.setDate(expiry.addingTimeInterval(-1))
        guard case .found = await bridge.load(handle: handle) else {
            return XCTFail("A clock rewind must preserve the receipt within its recovery window")
        }
        clock.setDate(expiry)
        guard case .missing = await bridge.load(handle: handle) else {
            return XCTFail("The retired issuance watermark must allow the restored receipt to expire")
        }
    }

    @MainActor
    func testBroadcastKeepsItsResultWhenNeitherStoreCanConfirmPublication() async throws {
        for (index, visibleAfterFailure) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 77_590 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let profile = defaultProfileURL
            let pending = try Data(contentsOf: profile)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            if visibleAfterFailure { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "insufficient funds")))) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let expected = try XCTUnwrap(result.response(for: execution.permit))

            let outage = LockedTestValue(true)
            let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            let store = removalStore(configureIO: { io in
                let base = io
                io.replace = { data, url in
                    if outage.value && url == indexURL { throw Failure.injectedWrite }
                    if outage.value && url == profile {
                        if visibleAfterFailure { try base.replace(data, url) }
                        throw Failure.injectedWrite
                    }
                    try base.replace(data, url)
                }
                io.synchronizePublishedFile = { url in
                    if outage.value && url == profile { throw Failure.injectedWrite }
                    try base.synchronizePublishedFile(url)
                }
            })
            for _ in 0..<2 {
                guard case .retry = store.attemptCompletion(permit: execution.permit, result: result) else {
                    return XCTFail("The live broadcaster must retain the outcome until publication is durable")
                }
            }
            let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertFalse(try lock.tryAcquireExisting())
            lock.release()
            outage.value = false
            let completed = await ExtensionBridge(store: store).complete(permit: execution.permit, result: result)
            XCTAssertEqual(completed, .persisted)
            try pending.write(to: profile, options: .atomic)
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    func testManualEthereumReplacementsWaitForThePreviousOperationToFinish() async throws {
        let first = try makeTransactionFixture(id: 77_100)
        let handle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
        let owner = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(owner)

        let profile = UUID()
        let second = try makeTransactionFixture(id: 77_101, profileIdentifier: profile)
        let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: profile)).handle
        let claim = try approvalClaim(await bridge.claim(handle: secondHandle))
        XCTAssertTrue(claim.adoptForExecution())
        let replacement = try reviewedApproval(claim)

        let whileSigning = await bridge.authorize(claim: claim, approval: replacement)
        XCTAssertEqual(whileSigning, .nonceConflict)
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let whileBroadcasting = await bridge.authorize(claim: claim, approval: replacement)
        XCTAssertEqual(whileBroadcasting, .nonceConflict)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: replacement) else {
            return XCTFail("The completed operation should allow a manual replacement")
        }
        permit.releaseLease()
    }

    @MainActor
    func testDisplacedOperationLockDirectoryStillFencesSigningAndBroadcast() async throws {
        let fixture = try makeTransactionFixture(id: 78_841)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let primary = operationLockURL(handle)
        let directory = primary.deletingLastPathComponent()
        let alias = rootURL.appendingPathComponent("ethereum-owner-" + primary.lastPathComponent)
        let saved = rootURL.appendingPathComponent("displaced-locks", isDirectory: true)
        let manager = FileManager.default
        let observer = ExtensionRequestStoreFiles(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(messages: .testingEnglish))
        func observedLocks() throws -> Set<String> {
            try observer.withRequiredLock { try observer.observedHeldOperationLockNamesLocked() }
        }
        try manager.moveItem(at: directory, to: saved)
        XCTAssertTrue(try observedLocks().contains(primary.lastPathComponent))
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data().write(to: primary)
        XCTAssertTrue(try observedLocks().contains(primary.lastPathComponent))

        let profile = UUID()
        let other = try makeTransactionFixture(id: 78_842, profileIdentifier: profile)
        let replacementHandle = try accepted(await bridge.enqueue(ingress: other.ingress, profileIdentifier: profile)).handle
        let replacementClaim = try approvalClaim(await bridge.claim(handle: replacementHandle))
        XCTAssertTrue(replacementClaim.adoptForExecution())
        let replacement = try reviewedApproval(replacementClaim)
        let whileSigning = await bridge.authorize(claim: replacementClaim, approval: replacement)
        XCTAssertEqual(whileSigning, .nonceConflict)
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        await bridge.performMaintenance(profileIdentifier: nil)
        guard case .executing = await bridge.claim(handle: handle) else { return XCTFail("The displaced owner still holds the checkpoint") }
        let automatic = try await authorizeAutomaticNonce("0x0", id: 78_843)
        XCTAssertEqual(automatic, .nonceConflict)
        let whileBroadcasting = await bridge.authorize(claim: replacementClaim, approval: replacement)
        XCTAssertEqual(whileBroadcasting, .nonceConflict)

        let broadcast = try XCTUnwrap(execution.broadcast)
        let sender = StorageBroadcastSender()
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let settled = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(settled, .persisted)
        XCTAssertEqual(sender.calls, 1)
        guard case .authorized(let permit) = await bridge.authorize(claim: replacementClaim, approval: replacement)
        else { return XCTFail("Settlement releases the nonce for an explicit replacement") }
        permit.releaseLease()
        await bridge.performMaintenance()
        XCTAssertFalse(manager.fileExists(atPath: alias.path))
        XCTAssertFalse(try observedLocks().contains(primary.lastPathComponent))
    }

    func testMissingNonceOwnerPathsRequireProofOfForeignProcessExit() throws {
        let files = ExtensionRequestStoreFiles(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(messages: .testingEnglish))
        let handle = RequestHandle(id: 78_846, token: .init(value: UUID()), profileIdentifier: nil)
        func ownerStatus(pid: Int32) throws -> ExtensionRequestStoreFiles.OperationLockStatus {
            let fields: [String: Any] = ["device": 1, "inode": 1, "processID": pid, "processInstance": UUID().uuidString]
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            let identity = try PropertyListDecoder().decode(ExtensionRequestStoreFiles.NonceLockIdentity.self, from: data)
            return try files.withRequiredLock { files.nonceOwnerStatusLocked(handle: handle, identity: identity) }
        }
        XCTAssertEqual(try ownerStatus(pid: 1), .unavailable)
        XCTAssertEqual(try ownerStatus(pid: .max), .unlocked)
    }

    @MainActor
    func testMissingAdmissionWaitsForTheOriginalLockWhenBothNamesAreDisplaced() async throws {
        let fixture = try makeTransactionFixture(id: 78_844)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let before = try Data(contentsOf: defaultProfileURL)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        try before.write(to: defaultProfileURL, options: .atomic)
        let manager = FileManager.default
        let primary = operationLockURL(handle)
        let alias = rootURL.appendingPathComponent("ethereum-owner-" + primary.lastPathComponent)
        let savedAlias = rootURL.appendingPathComponent("saved-owner")
        try manager.removeItem(at: primary)
        try manager.moveItem(at: alias, to: savedAlias)
        try Data().write(to: primary)
        let poller = pollerForMissingTransfer(bridge)
        func poll() async -> ExtensionBridge.ResponseReadResult {
            await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
                              maintenance: .none, access: .document(document))
        }
        guard case .unavailable = await poll() else { return XCTFail("A replacement file cannot prove the live owner exited") }
        let blocked = try await authorizeAutomaticNonce("0x0", id: 78_845)
        XCTAssertEqual(blocked, .nonceConflict)
        try manager.moveItem(at: savedAlias, to: alias)
        guard case .pending = await poll() else { return XCTFail("The restored link must observe the original held flock") }
        execution.releaseLease()
        guard case .response = await poll() else { return XCTFail("A verified release must recover the checkpoint") }
    }

    @MainActor
    func testOwnerReleaseDuringNonceReadWaitsForVerifiedRecovery() async throws {
        let fixture = try makeTransactionFixture(id: 77_463)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let other = try makeTransactionFixture(id: 77_464)
        _ = try accepted(await bridge.enqueue(ingress: other.ingress, profileIdentifier: nil))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)

        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                guard url == indexURL else { return read(url, limit) }
                execution.releaseLease()
                return .unavailable
            }
        })
        func delivery() async -> ExtensionBridge.ResponseReadResult {
            await observer.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            )
        }
        guard case .pending = await delivery() else { return XCTFail("The first observation saw a live owner") }
        guard case .unavailable = await delivery() else { return XCTFail("The orphan needs readable nonce evidence") }
        let delivered = try await deliveredAuthority(handle)
        XCTAssertEqual(delivered.response as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
    }

    @MainActor
    func testMalformedEthereumNonceKeysAndDuplicateOwnersQuarantineTheIndex() async throws {
        guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x5", id: 77_110) else {
            return XCTFail("Expected a valid nonce reservation")
        }
        defer { permit.releaseLease() }
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let original = try Data(contentsOf: url)
        let valid = try nonceReservations(in: original)
        var stored = try XCTUnwrap(PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any])
        let invalidFields: [(String, Any)] = [("chainID", 0), ("address", Data(count: 19)), ("nonce", Data(count: 31))]
        var invalidIndexes = [("duplicate owner", valid + valid)]
        var alias = try XCTUnwrap(valid.first)
        alias["token"] = ["value": UUID().uuidString]
        invalidIndexes.append(("duplicate enqueue attempt", valid + [alias]))
        for (field, invalid) in invalidFields {
            var entries = valid
            var key = try XCTUnwrap(entries[0]["key"] as? [String: Any])
            key[field] = invalid
            entries[0]["key"] = key
            invalidIndexes.append((field, entries))
        }
        for (field, entries) in invalidIndexes {
            stored["reservations"] = entries
            let data = try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0)
            try data.write(to: url)
            for ext in ["sha256", "used"] {
                try Data(SHA256.hash(data: data)).write(to: url.deletingPathExtension().appendingPathExtension(ext))
            }
            let result = try await authorizeAutomaticNonce("0x5", id: 77_111)
            XCTAssertEqual(result, .retryablePersistenceFailure, field)
            let marker = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
            XCTAssertNotNil(marker["nonceQuarantineStartUptime"], field)
        }
    }

    @MainActor
    func testOrphanedBroadcastCheckpointRecoversAcceptanceAfterTerminalProfileWriteFails() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_460)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)

        let profile = defaultProfileURL
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: { uptime.value }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == profile { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })
        let completion = await writer.complete(permit: execution.permit, result: result)
        XCTAssertEqual(completion, .retryablePersistenceFailure)
        _ = try firstStoredState("broadcastPrepared")

        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        uptime.value += horizon
        clock.setDate(clock.date.addingTimeInterval(horizon))
        bridge = makeNonceReservationBridge(uptime: uptime)
        guard case .authorized(let next) = try await authorizeAutomaticNonce("0x0", id: 77_466) else {
            return XCTFail("An orphaned response must not extend the nonce hold")
        }
        next.releaseLease()
        _ = try firstStoredState("broadcastPrepared")
        let remaining = ExtensionBridge.responseExpiry - horizon + 1
        uptime.value += remaining
        clock.setDate(clock.date.addingTimeInterval(remaining))
        await bridge.performMaintenance()
        let delivered = try await deliveredAuthority(handle)
        let expected = try XCTUnwrap(result.response(for: execution.permit))
        XCTAssertEqual(delivered.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(sender.calls, 1)
    }

    @MainActor
    func testNoncePruningRequiresDurableTerminalProfile() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        var executions = [(ReviewedExecution, ApprovedCompletion)]()
        for index in 0..<2 {
            let fixture = try makeTransactionFixture(id: 77_510 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            if index == 1 { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            executions.append((execution, try XCTUnwrap(sent)))
        }

        let profileURL = defaultProfileURL
        var operations = DurableProfilePersistence.Operations.live
        operations.syncDirectory = { _ in throw Failure.injectedWrite }
        let failingProfile = DurableProfilePersistence(directoryBoundary: rootURL, operations: operations)
        let profileSynchronizations = LockedTestValue(0)
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: { uptime.value }, configureIO: { io in
            let base = io
            io.replace = { data, url in
                if url == profileURL { return try failingProfile.replace(data, at: url) }
                try base.replace(data, url)
            }
            io.synchronizePublishedFile = { url in
                if url == profileURL {
                    profileSynchronizations.increment()
                    return try failingProfile.synchronizePublishedFile(at: url)
                }
                try base.synchronizePublishedFile(url)
            }
        })
        for (execution, result) in executions {
            let completed = await writer.complete(permit: execution.permit, result: result)
            XCTAssertEqual(completed, .retryablePersistenceFailure)
        }
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        for (execution, result) in executions {
            let row = try XCTUnwrap(records.first { $0["id"] as? Int == execution.permit.handle.id })
            let completed = try XCTUnwrap((row["state"] as? [String: Any])?["completed"] as? [String: Any])
            let response = try XCTUnwrap(result.response(for: execution.permit))
            XCTAssertEqual(completed["response"] as? Data,
                           ExtensionResponseEncoder(messages: .testingEnglish).exactResponseData(response))
        }
        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let evidence = try Data(contentsOf: indexURL)
        let recoveryDeadline = try XCTUnwrap(executions.map { $0.0.permit.request.admissionDeadline }.max())
            .addingTimeInterval(ExtensionBridge.responseExpiry)
        uptime.value += recoveryDeadline.timeIntervalSince(clock.date)
        clock.setDate(recoveryDeadline)
        await writer.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(profileSynchronizations.value, 1)
        XCTAssertEqual(try Data(contentsOf: indexURL), evidence)
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: indexURL)).isEmpty)
    }

    @MainActor
    func testLiveBroadcastCompletesAfterProfileRollbackWithUnavailableNonceEvidence() async throws {
        enum Rollback { case earlierClaim, currentClaim, pending }
        for (index, snapshot) in [Rollback.earlierClaim, .currentClaim, .pending].enumerated() {
            let profile = UUID()
            let fixture = try makeTransactionFixture(id: 77_470 + index, profileIdentifier: profile)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)).handle
            let url = profileURL(profile)
            var rollback = try Data(contentsOf: url)
            if snapshot == .earlierClaim {
                let earlier = try approvalClaim(await bridge.claim(handle: handle))
                rollback = try Data(contentsOf: url)
                let abandoned = await bridge.abandon(claim: earlier)
                XCTAssertEqual(abandoned, .persisted)
            }
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            if snapshot == .currentClaim { rollback = try Data(contentsOf: url) }
            let execution = try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true))
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)
            try rollback.write(to: url, options: .atomic)

            let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            if snapshot == .pending { try Data([0xff]).write(to: indexURL) }
            let writer = removalStore(configureIO: { io in
                if snapshot != .pending {
                    let read = io.readSnapshot
                    io.readSnapshot = { url, limit in url == indexURL ? .unavailable : read(url, limit) }
                }
            })
            guard case .finished(.persisted) = writer.attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("The checkpoint owner must publish its RPC result while the index is unavailable")
            }
            let delivered = try await deliveredAuthority(handle)
            let expected = try XCTUnwrap(result.response(for: execution.permit))
            XCTAssertEqual(delivered.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
        }
    }

    func testJournalRejectionLimitCountsTheEntireEncodedResponse() throws {
        let request = try makeTransactionFixture(id: 77_839).request
        let encoder = ExtensionResponseEncoder(messages: .testingEnglish)
        func rejection(messageLength: Int) -> ResponseToExtension {
            EthereumDappRequestProcessor.transactionBroadcastResponse(to: request, expectedHash: "",
                recoveryResponse: EthereumDappRequestProcessor.transactionSubmissionUnknownResponse(to: request),
                result: .rejected(.ethereum(.rpc(.serverError(-32_000, String(repeating: "x", count: messageLength))))))
                .markingApprovalCommitted()
        }
        let overhead = try XCTUnwrap(encoder.exactResponseData(rejection(messageLength: 1))).count - 1
        for size in [4096, 4097] {
            let response = rejection(messageLength: size - overhead)
            let full = try XCTUnwrap(encoder.boundedResponseData(response, request: request))
            XCTAssertEqual(full.count, size)
            let compact = try XCTUnwrap(encoder.journalRejectionData(response, responseData: full))
            if size == 4096 {
                XCTAssertEqual(compact, full)
            } else {
                let fallback = try XCTUnwrap(response.usingOversizedErrorFallback)
                XCTAssertEqual(compact, encoder.exactResponseData(fallback))
                XCTAssertLessThan(compact.count, 4096)
            }
        }
    }

    @MainActor
    func testNonceJournalLeavesRoomForEveryAdmittedOutcome() async throws {
        var executions = [ReviewedExecution]()
        for index in 0..<2 {
            let fixture = try makeTransactionFixture(id: 78_800 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            executions.append(try await reviewedExecution(claim, automaticNonce: String.hex(index, withPrefix: true)))
        }

        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        var index = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        var rows = try XCTUnwrap(index["reservations"] as? [[String: Any]])
        let template = try XCTUnwrap(rows.first)
        func rejectionData(id: Int, message: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["id": id, "provider": "ethereum", "name": "signTransaction", "kind": "error",
                "approvalCommitted": true, "authorizationFailure": false, "error": ["code": -32_000, "message": message]])
        }
        let envelopeSize = try rejectionData(id: 79_000, message: "").count
        let diagnostic = String(repeating: "x", count: ExtensionResponseEncoder.maximumJournalRejectionBytes - envelopeSize)
        for offset in 0..<407 {
            var row = template
            var key = try XCTUnwrap(row["key"] as? [String: Any])
            key["nonce"] = BigUInt(UInt64(100 + offset)).toData(minLength: 32)
            row["key"] = key
            let id = 79_000 + offset
            row["requestID"] = id
            row["token"] = ["value": UUID().uuidString]
            row["claimID"] = UUID().uuidString
            row["enqueueAttempt"] = attempt(for: id)
            row["phase"] = "rejected"
            row["requestFingerprint"] = Data(SHA256.hash(data: Data("request-\(id)".utf8)))
            row["transactionHash"] = Data(SHA256.hash(data: Data(String(id).utf8)))
            row["rejectionResponse"] = try rejectionData(id: id, message: diagnostic)
            rows.append(row)
        }
        index["reservations"] = rows
        let data = try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
        let digest = Data(SHA256.hash(data: data))
        for ext in ["sha256", "used"] {
            try digest.write(to: url.deletingPathExtension().appendingPathExtension(ext), options: .atomic)
        }

        let overflow = try await authorizeAutomaticNonce("0x2", id: 78_802)
        XCTAssertEqual(overflow, .retryablePersistenceFailure)
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender",
            dataJSON: String(decoding: try JSONEncoder().encode(String(repeating: "x", count: 3_800)), as: UTF8.self)))))
        for execution in executions {
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let result = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let completion = try await completeReviewedExecution(execution, result: XCTUnwrap(result))
            XCTAssertEqual(completion, .persisted)
            sender.ethereumOutcome = nil
        }
        let settled = try nonceReservations(in: Data(contentsOf: url))
        let rejected = try XCTUnwrap(settled.first { $0["requestID"] as? Int == 78_800 })
        XCTAssertEqual(rejected["phase"] as? String, "rejected")
        XCTAssertGreaterThan(try XCTUnwrap(rejected["rejectionResponse"] as? Data).count, 3_800)
        XCTAssertEqual(settled.first { $0["requestID"] as? Int == 78_801 }?["phase"] as? String, "accepted")
        guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x0", id: 78_803) else {
            return XCTFail("Settlement must free both the rejected nonce and unused storage for another reservation")
        }
        permit.releaseLease()
    }

    @MainActor
    func testLargeRejectedTransfersKeepFullProfileDiagnosticsAndReleaseTheSameNonce() async throws {
        let count = 9
        let nonce = "0x7"
        let detail = String(repeating: "x", count: 240 * 1024)
        let dataJSON = String(decoding: try JSONEncoder().encode(["detail": detail]), as: UTF8.self)
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender", dataJSON: dataJSON))))
        var rollback: (RequestHandle, Data)?
        for index in 0..<count {
            let fixture = try makeTransactionFixture(id: 77_840 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if index == count - 1 { rollback = (handle, try Data(contentsOf: defaultProfileURL)) }
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatched = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let completed = try await completeReviewedExecution(execution, result: XCTUnwrap(dispatched))
            XCTAssertEqual(completed, .persisted)
            let delivered = try await deliveredAuthority(handle)
            let error = try XCTUnwrap(delivered.response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32_000)
            XCTAssertEqual(error["message"] as? String, "invalid sender")
            XCTAssertEqual(error["data"] as? [String: String], ["detail": detail])
        }

        let journal = try Data(contentsOf: rootURL.appendingPathComponent("ethereum-nonce-reservations.state"))
        XCTAssertEqual(try nonceReservations(in: journal).count, count)
        XCTAssertLessThan(journal.count, count * ExtensionResponseEncoder.maximumJournalRejectionBytes)
        let (handle, pendingProfile) = try XCTUnwrap(rollback)
        try pendingProfile.write(to: defaultProfileURL, options: .atomic)
        guard case .responded = await bridge.claim(handle: handle) else {
            return XCTFail("Expected the journal to recover the rejection after profile rollback")
        }
        let recovered = try await deliveredAuthority(handle)
        let error = try XCTUnwrap(recovered.response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32_000)
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
        XCTAssertNil(error["data"])
        XCTAssertEqual(recovered.response["approvalCommitted"] as? Bool, true)
        XCTAssertEqual(sender.calls, count)
    }

    @MainActor
    func testRejectedBroadcastSurvivesTerminalProfileWriteFailureAndReleasesNonce() async throws {
        let outcomes: [BroadcastResult] = [.rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))),
                                           .notSubmitted(.ethereum(.rpc(.notSubmitted)))]
        for (index, outcome) in outcomes.enumerated() {
            let profile = UUID()
            let fixture = try makeTransactionFixture(id: 77_480 + index, profileIdentifier: profile)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let nonce = String.hex(index, withPrefix: true)
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = outcome
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)

            let target = profileURL(profile)
            let failing = removalStore(configureIO: { io in
                let replace = io.replace
                io.replace = { data, url in
                    if url == target { throw Failure.injectedWrite }
                    try replace(data, url)
                }
            })
            guard case .finished(.retryablePersistenceFailure) = failing.attemptCompletion(permit: execution.permit, result: result)
            else { return XCTFail("Expected terminal profile publication to fail") }
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .authorized(let next) = try await authorizeAutomaticNonce(nonce, id: 77_490 + index)
            else { return XCTFail("A definitive rejection must release the nonce before profile recovery") }
            next.releaseLease()
            let delivered = try await deliveredAuthority(handle)
            let expected = try XCTUnwrap(result.response(for: execution.permit))
            XCTAssertEqual(delivered.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
        }
    }

    @MainActor
    func testUnavailableNonceEvidenceDefersRejectionAndExpiryUntilAcceptanceCanBeRestored() async throws {
        let fixture = try makeTransactionFixture(id: 77_461)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let unrelated = try makeFixture(id: 77_462, name: "requestAccounts")
        let other = try accepted(await bridge.enqueue(ingress: unrelated.ingress, profileIdentifier: nil)).handle
        let pending = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        let result = try XCTUnwrap(sent)
        let completed = await bridge.complete(permit: execution.permit, result: result)
        XCTAssertEqual(completed, .persisted)
        try pending.write(to: defaultProfileURL, options: .atomic)

        let outage = LockedTestValue(true)
        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        bridge = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                if url == indexURL && outage.value { return .unavailable }
                return read(url, limit)
            }
        })
        let rejection = await bridge.reject(handle: handle)
        XCTAssertEqual(rejection, .retryablePersistenceFailure)
        guard case .partial(let snapshots, let deferred) = await bridge.list(profileIdentifier: nil),
              case .partial(let recoverable) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("The unrelated request must remain visible during recovery")
        }
        XCTAssertEqual(deferred, [handle])
        XCTAssertEqual(Set(snapshots.keys), [other])
        XCTAssertEqual(recoverable.map(\.handle), [other])
        let otherRejection = await bridge.reject(handle: other)
        XCTAssertEqual(otherRejection, .persisted)
        guard case .partial(let completedRequests) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("The completed request must be recoverable while the transaction is deferred")
        }
        XCTAssertEqual(completedRequests.map(\.handle), [other])
        XCTAssertEqual(completedRequests.map(\.state), [.completed])
        let acknowledged = await bridge.acknowledgeResponse(handle: other, configurationKey: unrelated.request.configurationKey, access: .worker)
        XCTAssertEqual(acknowledged, .persisted)
        guard case .partial(let remaining) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("A deferred transaction must keep the queue pending after acknowledgement")
        }
        XCTAssertTrue(remaining.isEmpty)
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(1))
        await bridge.performMaintenance(profileIdentifier: nil)
        guard case .unavailable = await bridge.load(handle: handle) else { return XCTFail("Recovery must wait for nonce evidence") }
        let status = await bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(status, .pending)

        outage.value = false
        let delivered = try await deliveredAuthority(handle)
        let expected = try XCTUnwrap(result.response(for: execution.permit))
        XCTAssertEqual(delivered.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
    }

    @MainActor
    func testCorruptNonceIndexAfterDispatchPreservesKnownBroadcastResult() async throws {
        let testRoot = try XCTUnwrap(rootURL)
        defer { rootURL = testRoot }
        enum Damage { case corrupt, missingFile, missingEntry, previousSnapshot }
        let cases: [(accepted: Bool, damage: Damage, contenderFirst: Bool)] = [
            (false, .corrupt, false), (true, .corrupt, false), (true, .missingFile, false), (true, .missingEntry, false),
            (true, .missingFile, true), (true, .missingEntry, true), (true, .previousSnapshot, true)
        ]
        for (index, scenario) in cases.enumerated() {
            rootURL = testRoot.appendingPathComponent("scenario-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            let id = 77_070 + index * 2
            var previousSnapshot: Data?
            if scenario.damage == .previousSnapshot {
                guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x9", id: 77_093) else {
                    return XCTFail("Expected an independent reservation")
                }
                previousSnapshot = try Data(contentsOf: url)
                permit.releaseLease()
            }
            let fixture = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            if !scenario.accepted { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let result = try XCTUnwrap(sent)
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            switch scenario.damage {
            case .corrupt: try Data([0xff]).write(to: url)
            case .missingFile: try FileManager.default.removeItem(at: url)
            case .missingEntry:
                let stored = try Data(contentsOf: url)
                var index = try XCTUnwrap(PropertyListSerialization.propertyList(from: stored, format: nil) as? [String: Any])
                index["reservations"] = []
                try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0).write(to: url)
            case .previousSnapshot: try XCTUnwrap(previousSnapshot).write(to: url)
            }
            if scenario.contenderFirst {
                bridge = makeBridge(clock: { [clock = clock!] in clock.date })
                let contender = try await authorizeAutomaticNonce("0x0", id: 77_090)
                XCTAssertEqual(contender, .retryablePersistenceFailure)
            }

            let store = removalStore()
            guard case .finished(.persisted) = store.attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("The response must remain publishable during nonce quarantine")
            }
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response as NSDictionary, expected as NSDictionary)
            let reuse = try await authorizeAutomaticNonce("0x0", id: id + 1)
            XCTAssertEqual(reuse, .retryablePersistenceFailure)
        }
    }

    @MainActor
    func testAutomaticEthereumNonceIsReservedAcrossProfilesAndAfterSuccessfulBroadcast() async throws {
        let first = try makeTransactionFixture(id: 76_201)
        let firstHandle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
        let secondProfile = UUID()
        let account = authorityTestAccount()
        let bare = WalletAccountDescriptor(walletID: account.walletID, coin: .ethereum,
            normalizedAddress: account.normalizedAddress.cleanHex, derivationPath: account.derivationPath)
        let second = try makeTransactionFixture(id: 76_202, profileIdentifier: secondProfile, sender: bare)
        let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: secondProfile)).handle
        let secondClaim = try approvalClaim(await bridge.claim(handle: secondHandle))
        XCTAssertTrue(secondClaim.adoptForExecution())
        let stale = try reviewedApproval(secondClaim, automaticNonce: "0x00")
        let firstClaim = try approvalClaim(await bridge.claim(handle: firstHandle))
        let firstExecution = try await reviewedExecution(firstClaim, automaticNonce: "0x0")
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let whileSigning = await observer.authorize(claim: secondClaim, approval: stale)
        XCTAssertEqual(whileSigning, .nonceConflict)

        let checkpoint = await prepareReviewedBroadcast(firstExecution)
        XCTAssertEqual(checkpoint, .persisted)
        let whileSending = await observer.authorize(claim: secondClaim, approval: stale)
        XCTAssertEqual(whileSending, .nonceConflict)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(firstExecution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(firstExecution.dispatch), broadcaster: sender)
        let completed = await completeReviewedExecution(firstExecution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)
        XCTAssertEqual(sender.calls, 1)

        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        let afterBroadcast = await restarted.authorize(claim: secondClaim, approval: stale)
        XCTAssertEqual(afterBroadcast, .nonceConflict)
        let replacement = try reviewedApproval(secondClaim)
        guard case .authorized(let permit) = await restarted.authorize(claim: secondClaim, approval: replacement) else {
            return XCTFail("An explicitly selected replacement nonce must remain usable")
        }
        let abandoned = await restarted.abandon(permit: permit)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testFirstManualPopupNonceSurvivesInterruptionBeforeConflictReturnsToReview() async throws {
        enum Interruption: CaseIterable { case beforeReservation, afterConflict, failedReturn }
        let manualNonce = "0x1234"
        guard case .authorized(let owner) = try await authorizeAutomaticNonce(manualNonce, id: 76_286) else {
            return XCTFail("Expected the competing reservation")
        }
        defer { owner.releaseLease() }
        for (index, interruption) in Interruption.allCases.enumerated() {
            let fixture = try makeTransactionFixture(id: 76_287 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: manualNonce)
            let review = try Self.popupNonceReview(consent)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
            XCTAssertTrue(claim.adoptForExecution())
            XCTAssertEqual(claim.binding, consent.binding)
            let profile = defaultProfileURL
            let failing = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let base = io
                io.replace = { data, url in
                    if url == profile { throw Failure.injectedWrite }
                    try base.replace(data, url)
                }
            })
            if interruption != .beforeReservation {
                let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                    action: consent.intent.action, decision: consent.decision)).get()
                let result = await failing.authorize(claim: claim, approval: approval)
                XCTAssertEqual(result, .nonceConflict)
            }
            if interruption == .failedReturn {
                let returned = await failing.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
                XCTAssertEqual(returned, .retryablePersistenceFailure)
            }
            claim.releaseUnapproved()
            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await restarted.load(handle: handle),
                  case .queued(_, .unowned) = recovered.state, let binding = recovered.requestBinding else { throw Failure.expectedValue }
            XCTAssertEqual(binding.replacementNonce?.nonce, manualNonce)
            XCTAssertNotEqual(binding, consent.binding)
            XCTAssertFalse(claim.adoptForExecution())
            let rejected = await restarted.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
        }
    }

    @MainActor
    func testRestartedNonceConflictRestoresOnlyTheReviewedReplacement() async throws {
        let nonce = "0xfffffffffffffffe"
        guard case .authorized(let other) = try await authorizeAutomaticNonce(nonce, id: 76_281) else {
            return XCTFail("Expected a conflicting reservation")
        }
        defer { other.releaseLease() }
        let fixture = try makeTransactionFixture(id: 76_282)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: nonce)
        guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else { throw Failure.expectedValue }
        XCTAssertTrue(claim.adoptForExecution())
        let oldApproval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision)).get()
        let conflict = await bridge.authorize(claim: claim, approval: oldApproval)
        XCTAssertEqual(conflict, .nonceConflict)
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let base = io
            io.replace = { data, url in
                try base.replace(data, url)
                throw Failure.injectedWrite
            }
        })
        let returned = await writer.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        XCTAssertFalse(consent.authorizationIsAvailable)
        other.releaseLease()

        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let restored) = await restarted.load(handle: handle),
              case .queued = restored.state, let binding = restored.requestBinding else { throw Failure.expectedValue }
        XCTAssertEqual(binding.replacementNonce?.nonce, nonce)
        XCTAssertNotEqual(restored.requestBinding, original.requestBinding)
        XCTAssertEqual(restored.nativeDeliveryReceipt, original.nativeDeliveryReceipt)
        XCTAssertEqual(restored.request?.admissionDeadline, original.request?.admissionDeadline)
        let repeatedClaim = await restarted.claimNativeExecution(consent: consent)
        XCTAssertEqual(repeatedClaim, .reviewRequired)
        let otherOldConsent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: nonce)
        let staleClaim = await restarted.claimNativeExecution(consent: otherOldConsent)
        XCTAssertEqual(staleClaim, .ownershipLost)
        let account = try XCTUnwrap(binding.request.authorizedAccount)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        let processor = requestProcessorForTesting()
        guard case .approval(let intent) = await processor.prepare(binding, catalog: catalog) else { throw Failure.expectedValue }
        let review = NativeApprovalReview(intent: intent, clock: { [clock = clock!] in clock.date }, receipt: restored.nativeDeliveryReceipt)
        guard case .approveTransaction(let action) = review.action else { throw Failure.expectedValue }
        XCTAssertTrue(review.isRetryingReplacementTransaction)
        XCTAssertEqual(action.transaction.nonce, nonce)
        XCTAssertFalse(action.transaction.nonceIsAutomatic)

        let network = EthereumNetwork(chainId: action.chain.chainId, name: action.chain.name, symbol: action.chain.symbol,
            nativeCurrencyDecimals: action.chain.nativeCurrencyDecimals,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let changed = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        guard case .immediate(.failure) = await changed.prepare(binding, catalog: catalog) else {
            return XCTFail("The explicit replacement was accepted on a different endpoint")
        }
        let fresh = try Self.reviewedConsent(restored, approvedAt: clock.date)
        guard case .claimed(let newClaim) = await restarted.claimNativeExecution(consent: fresh) else { throw Failure.expectedValue }
        XCTAssertTrue(newClaim.adoptForExecution())
        let stale = await restarted.authorize(claim: newClaim, approval: oldApproval)
        XCTAssertEqual(stale, .ownershipLost)
        let approval = try fresh.resolve(context: approvalResolutionContextForTesting(action: fresh.intent.action, decision: fresh.decision)).get()
        guard case .authorized(let permit) = await restarted.authorize(claim: newClaim, approval: approval),
              permit.consumeExecution(), let result = ApprovedCompletion.failure(.userRejected, permit: permit) else { throw Failure.expectedValue }
        let complete = await restarted.complete(permit: permit, result: result)
        XCTAssertEqual(complete, .persisted)
        let repeated = await restarted.complete(permit: permit, result: result)
        XCTAssertEqual(repeated, .persisted)
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })["replacementNonce"])
    }

    @MainActor
    func testLaterReviewReturnsWithTheLatestNonceChoice() async throws {
        let fixture = try makeTransactionFixture(id: 76_283)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let choices: [(manual: String?, automatic: String?, afterConflict: Bool)] = [
            ("0x11", nil, true), ("0x12", nil, false), (nil, "0x19", false)
        ]
        for choice in choices {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
                automaticNonce: choice.automatic, manualNonce: choice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let returned = await bridge.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: choice.afterConflict)
            XCTAssertEqual(returned, .persisted)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let reopened) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(reopened.requestBinding?.replacementNonce?.nonce, choice.manual)
        }
    }

    func testMalformedReplacementNonceIsUnavailableAndPreservesStoredRequest() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        for (nonce, digestBytes) in [("0x00", 32), ("0x1", 31)] {
            try mutateFirstStoredRecord { record in
                record["replacementNonce"] = ["nonce": nonce, "networkDigest": Data(repeating: 0, count: digestBytes)]
            }
            let before = try Data(contentsOf: defaultProfileURL)
            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .unavailable = await restarted.load(handle: handle) else {
                return XCTFail("A malformed replacement draft produced a review")
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        }
    }

    @MainActor
    func testCancelledPopupCannotClearALaterClaimWithTheSameNonce() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let nonce = "0x11"
        func popupClaim() async throws -> (ExtensionBridge.ApprovalClaim, ReviewConsent) {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: nonce)
            let review = try Self.popupNonceReview(consent)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
            XCTAssertTrue(claim.adoptForExecution())
            return (claim, consent)
        }
        let (cancelled, _) = try await popupClaim()
        let released = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(released, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let reset) = await bridge.load(handle: handle), let binding = reset.requestBinding else { throw Failure.expectedValue }
        XCTAssertNil(binding.replacementNonce)

        let (next, consent) = try await popupClaim()
        let owned = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(owned, .ownershipLost)
        let returned = await bridge.returnToReview(claim: next, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        let stale = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(stale, .ownershipLost)
        guard case .found(let pending) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(pending.requestBinding?.replacementNonce?.nonce, nonce)
    }

    @MainActor
    func testInterruptedPopupDraftRebuildsOnAChangedEndpoint() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x11")
        let review = try Self.popupNonceReview(consent)
        let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
        XCTAssertTrue(claim.adoptForExecution())

        let url = defaultProfileURL
        let failing = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, destination in
                if destination == url { throw Failure.injectedWrite }
                try replace(data, destination)
            }
        })
        XCTAssertEqual(failing.abandon(claim: claim, discardPopupNonce: true), .retryablePersistenceFailure)
        claim.releaseUnapproved()
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
              let account = binding.request.authorizedAccount else { throw Failure.expectedValue }
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        guard case .approval(let original) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
              case .approveTransaction(let originalAction) = original.action else { throw Failure.expectedValue }
        XCTAssertEqual(originalAction.transaction.nonce, "0x11")

        let changedCatalog = WalletReviewCatalog(identity: .init(generation: UUID(), catalogData: catalog.identity.catalogData),
                                                 orderedAccounts: catalog.orderedAccounts)
        guard case .approval(let rebuilt) = await requestProcessorForTesting().prepare(binding, catalog: changedCatalog),
              case .approveTransaction(let freshAction) = rebuilt.action else { throw Failure.expectedValue }
        XCTAssertNil(freshAction.transaction.nonce)

        let network = EthereumNetwork(chainId: originalAction.chain.chainId, name: "Updated", symbol: originalAction.chain.symbol,
            nativeCurrencyDecimals: originalAction.chain.nativeCurrencyDecimals,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        guard case .approval(let fresh) = await processor.prepare(binding, catalog: catalog),
              case .approveTransaction(let action) = fresh.action else { return XCTFail("A draft must allow a fresh review on the new RPC") }
        XCTAssertNil(action.transaction.nonce)
        XCTAssertFalse(NativeApprovalReview(intent: fresh).isRetryingReplacementTransaction)
    }

    @MainActor
    func testRetryingConfirmedNonceSurvivesAnInterruptedOrCancelledPopupClaim() async throws {
        let fixture = try makeTransactionFixture(id: 76_292)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
        let first = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(consent)))
        XCTAssertTrue(first.adoptForExecution())
        let conflict = await bridge.returnToReview(claim: first, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(conflict, .persisted)
        let retries: [(manual: String?, automatic: String?, cancel: Bool)] = [
            ("0x11", nil, false), ("0x11", nil, true), ("0x12", nil, true), (nil, "0x19", true)
        ]
        for retryChoice in retries {
            guard case .found(let confirmed) = await bridge.load(handle: handle), let binding = confirmed.requestBinding,
                  let saved = binding.replacementNonce else { throw Failure.expectedValue }
            XCTAssertNil(saved.popupDraft)
            let retry = try Self.reviewedConsent(confirmed, approvedAt: clock.date,
                automaticNonce: retryChoice.automatic, manualNonce: retryChoice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(retry)))
            XCTAssertTrue(claim.adoptForExecution())
            if retryChoice.cancel {
                let released = await bridge.abandon(claim: claim, discardPopupNonce: true)
                XCTAssertEqual(released, .persisted)
            } else {
                claim.releaseUnapproved()
            }
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(recovered.requestBinding?.replacementNonce, saved)
        }
    }

    @MainActor
    func testNativeRetryPreparesReplacementAgainWhenItsOriginalEndpointReturns() async throws {
        let fixture = try makeTransactionFixture(id: 76_299)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
        let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(consent)))
        XCTAssertTrue(claim.adoptForExecution())
        let returned = await bridge.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
              let receipt = pending.nativeDeliveryReceipt, let account = binding.request.authorizedAccount else { throw Failure.expectedValue }

        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        let original = requestProcessorForTesting()
        let network = EthereumNetwork(chainId: 1, name: "Changed RPC", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let changed = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        let outage = LockedTestValue(true)
        let failures = LockedTestValue(0)
        let url = defaultProfileURL
        let testClock = try XCTUnwrap(clock)
        let writer = makeBridge(clock: { testClock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, destination in
                if destination == url, outage.value { failures.increment(); throw Failure.injectedWrite }
                try replace(data, destination)
            }
        })
        var restored = false
        var preparations = 0
        let coordinator = NativeApprovalCoordinator(handle: handle, nativeDeliveryNonce: pending.nativeDeliveryNonce, store: writer,
            environment: nativeApprovalEnvironmentForTesting(now: { testClock.date }, authorityID: NativeApprovalTestAuthorization.authorityID,
                wait: { _ in await Task.yield() }, prepare: { current, _ in
                    XCTAssertEqual(current, binding)
                    preparations += 1
                    return await (restored ? original : changed).prepare(current, catalog: catalog)
                }))
        coordinator.start(nativeDeliveryOwner: receipt.owner)
        guard await expectEventually({ coordinator.isAwaitingAuthentication }) else { return }
        coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        guard await expectEventually({ coordinator.requiresExplicitReviewRetry }) else { return }
        XCTAssertEqual(failures.value, 1)
        restored = true
        outage.value = false
        coordinator.retryRecovery()
        guard await expectEventually({ coordinator.phase == .reviewing }),
              case .approval(let review) = coordinator.currentPresentation?.presentation,
              case .approveTransaction(let action) = review.action else { return XCTFail("Expected the restored replacement review") }
        XCTAssertEqual(action.transaction.nonce, "0x11")
        XCTAssertEqual(preparations, 2)
    }

    @MainActor
    func testImmediateReplacementRejectionRequiresItsOriginalBinding() async throws {
        for (index, native) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_296 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let manual = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
            let first = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(first.adoptForExecution())
            let saved = await bridge.returnToReview(claim: first, consent: manual, preservingReplacementNonce: true)
            XCTAssertEqual(saved, .persisted)
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
                  let account = binding.request.authorizedAccount else { throw Failure.expectedValue }
            let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
            let network = EthereumNetwork(chainId: 1, name: "Changed", symbol: "ETH", nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
            let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
            guard case .immediate(let stale) = await processor.prepare(binding, catalog: catalog) else { throw Failure.expectedValue }
            let automatic = try Self.reviewedConsent(pending, approvedAt: clock.date, automaticNonce: "0x12", nativeReceipt: pending.nativeDeliveryReceipt)
            let freshClaim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: automatic) else { throw Failure.expectedValue }
                freshClaim = claim
            } else {
                freshClaim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(automatic)))
            }
            XCTAssertTrue(freshClaim.adoptForExecution())
            let reset = await bridge.returnToReview(claim: freshClaim, consent: automatic)
            XCTAssertEqual(reset, .persisted)
            let result: ExtensionBridge.StoreMutationResult
            if native {
                let receipt = try XCTUnwrap(pending.nativeDeliveryReceipt)
                result = await bridge.completeNativeImmediate(handle: handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier, expectedBinding: binding, resolution: stale)
            } else {
                result = await bridge.completeImmediate(handle: handle, expectedBinding: binding, resolution: stale)
            }
            XCTAssertEqual(result, .ownershipLost)
            guard case .found(let current) = await bridge.load(handle: handle), case .queued = current.state,
                  let currentBinding = current.requestBinding,
                  case .approval = await processor.prepare(currentBinding, catalog: catalog) else {
                return XCTFail("A superseded replacement rejection must leave the new review usable")
            }
        }
    }

    @MainActor
    func testInterruptedAuthorizedPopupRecoversItsLatestNonceChoice() async throws {
        try await verifyRecoveredNonceChoice(abandonPermit: false)
    }

    @MainActor
    func testAbandoningAuthorizedPopupPersistsItsLatestNonceChoice() async throws {
        try await verifyRecoveredNonceChoice(abandonPermit: true)
    }

    @MainActor
    private func verifyRecoveredNonceChoice(abandonPermit: Bool) async throws {
        let fixture = try makeTransactionFixture(id: 76_285)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let originalConsent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: "0x11")
        let first = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(first.adoptForExecution())
        let returned = await bridge.returnToReview(claim: first, consent: originalConsent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)

        let choices: [(manual: String?, automatic: String?)] = [("0x12", nil), (nil, "0x19")]
        for choice in choices {
            guard case .found(let snapshot) = await bridge.load(handle: handle),
                  snapshot.requestBinding?.replacementNonce != nil else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
                automaticNonce: choice.automatic, manualNonce: choice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision)).get()
            guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval),
                  permit.consumeExecution() else { throw Failure.expectedValue }
            _ = try await preparedBroadcastForTesting(permit: permit, clock: { [clock = clock!] in clock.date })
            if abandonPermit {
                let result = await bridge.abandon(permit: permit)
                XCTAssertEqual(result, .persisted)
            } else {
                permit.releaseLease()
            }

            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await bridge.load(handle: handle),
                  case .queued(_, .unowned) = recovered.state, let binding = recovered.requestBinding else { throw Failure.expectedValue }
            XCTAssertEqual(binding.replacementNonce?.nonce, choice.manual)
            XCTAssertNotEqual(recovered.requestBinding, snapshot.requestBinding)
            XCTAssertFalse(consent.authorizationIsAvailable)
            let fresh = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(fresh.adoptForExecution())
            let stale = await bridge.authorize(claim: fresh, approval: approval)
            XCTAssertEqual(stale, .ownershipLost)
            let abandoned = await bridge.abandon(claim: fresh)
            XCTAssertEqual(abandoned, .persisted)
        }
    }

    @MainActor
    func testLiveNonceReservationSurvivesProfileRollbackUntilCheckpoint() async throws {
        let fixture = try makeTransactionFixture(id: 77_563)
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let pending = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        defer { execution.releaseLease() }
        let claimed = try Data(contentsOf: defaultProfileURL)

        try pending.write(to: defaultProfileURL, options: .atomic)
        let competing = try await authorizeAutomaticNonce("0x0", id: 77_564)
        XCTAssertEqual(competing, .nonceConflict)
        try claimed.write(to: defaultProfileURL, options: .atomic)
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        XCTAssertNotNil(execution.dispatch)

        let expected = execution.recoveryResponse.json(messages: .testingEnglish)
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        guard case .document(let owner) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let poller = pollerForMissingTransfer(bridge)
        let key = fixture.request.configurationKey
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, access: .document(owner))
        else { return XCTFail("A live broadcaster can still publish a definitive result") }
        execution.releaseLease()
        guard case .response(let delivery) = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(owner))
        else { return XCTFail("The orphaned checkpoint must identify the possibly submitted transaction") }
        XCTAssertEqual(delivery["response"] as? NSDictionary, expected as NSDictionary)
    }

    @MainActor
    func testReclaimingAPopupRequestDoesNotReviveItsAbandonedNonce() async throws {
        for (index, sameProfile) in [true, false].enumerated() {
            let id = 76_270 + index * 3
            let owner = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: owner.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let original = try await reviewedExecution(claim, automaticNonce: sameProfile ? "0x0" : nil)
            if sameProfile {
                let abandoned = await bridge.abandon(permit: original.permit)
                XCTAssertEqual(abandoned, .persisted)
            } else {
                original.releaseLease()
            }

            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            let retry = try approvalClaim(await restarted.claim(handle: handle))
            XCTAssertTrue(retry.adoptForExecution())
            let retryApproval = try reviewedApproval(retry, automaticNonce: "0x1")

            let profile: UUID? = sameProfile ? nil : UUID()
            let other = try makeTransactionFixture(id: id + 1, profileIdentifier: profile)
            let otherHandle = try accepted(await restarted.enqueue(ingress: other.ingress, profileIdentifier: profile)).handle
            let otherClaim = try approvalClaim(await restarted.claim(handle: otherHandle))
            XCTAssertTrue(otherClaim.adoptForExecution())
            let reuse = try reviewedApproval(otherClaim, automaticNonce: sameProfile ? nil : "0x0")
            guard case .authorized(let reusedPermit) = await restarted.authorize(claim: otherClaim, approval: reuse) else {
                return XCTFail("The new claim blocked the previous claim's nonce")
            }
            defer { reusedPermit.releaseLease() }
            guard case .authorized(let retryPermit) = await restarted.authorize(claim: retry, approval: retryApproval) else {
                return XCTFail("The new claim could not reserve its own nonce")
            }
            defer { retryPermit.releaseLease() }
            let conflict = try await authorizeAutomaticNonce("0x1", id: id + 2)
            XCTAssertEqual(conflict, .nonceConflict)
        }
    }

    @MainActor
    func testRolledBackPendingProfileRecoversItsBroadcastInsteadOfOfferingReview() async throws {
        enum Owner { case live, stopped, completed }
        for (index, owner) in [Owner.live, .stopped, .completed].enumerated() {
            let profile = UUID()
            let fixture = try makeTransactionFixture(id: 77_400 + index, profileIdentifier: profile)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)).handle
            let url = profileURL(profile)
            let pending = try Data(contentsOf: url)
            if owner == .live {
                guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
                let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x7")
                let initial = try approvalClaim(await bridge.claim(handle: handle))
                XCTAssertTrue(initial.adoptForExecution())
                let returned = await bridge.returnToReview(claim: initial, consent: consent, preservingReplacementNonce: true)
                XCTAssertEqual(returned, .persisted)
            }
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let nonce = String.hex(index, withPrefix: true)
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
            let rpcCompletion = try XCTUnwrap(sent)
            switch owner {
            case .live: break
            case .stopped:
                execution.releaseLease()
                clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(1))
            case .completed:
                let result = await completeReviewedExecution(execution, result: rpcCompletion)
                XCTAssertEqual(result, .persisted)
            }

            try pending.write(to: url, options: .atomic)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            let rejected = await bridge.reject(handle: handle)
            XCTAssertEqual(rejected, .ownershipLost)
            if owner == .live {
                guard case .found(let snapshot) = await bridge.load(handle: handle), snapshot.phase == .approving,
                      case .executing = await bridge.claim(handle: handle) else { return XCTFail("Expected the live broadcast") }
                let completed = await completeReviewedExecution(execution, result: rpcCompletion)
                XCTAssertEqual(completed, .persisted)
            }
            guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("Expected a terminal broadcast response") }
            let delivery = try await deliveredAuthority(handle)
            let expected = owner == .stopped ? execution.recoveryResponse : try XCTUnwrap(rpcCompletion.response(for: execution.permit))
            XCTAssertEqual(delivery.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            let independent = try await authorizeAutomaticNonce(nonce, id: 77_410 + index)
            XCTAssertEqual(independent, .nonceConflict)
        }
    }

    @MainActor
    func testMaintenancePrunesExpiredEthereumNoncesAndKeepsLiveOwners() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let digestURL = url.deletingPathExtension().appendingPathExtension("sha256")
        func requestIDs() throws -> [Int] {
            let data = try Data(contentsOf: url)
            XCTAssertEqual(try Data(contentsOf: digestURL), Data(SHA256.hash(data: data)))
            return try nonceReservations(in: data).map { try XCTUnwrap($0["requestID"] as? Int) }
        }

        await bridge.performMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: digestURL.path))
        let fixture = try makeTransactionFixture(id: 77_420)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        let settled = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(settled, .persisted)
        guard case .authorized(let live) = try await authorizeAutomaticNonce("0x1", id: 77_421) else {
            return XCTFail("Expected an independent live reservation")
        }

        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        uptime.value += horizon - 1
        await bridge.performMaintenance()
        XCTAssertEqual(try requestIDs(), [77_420, 77_421])
        uptime.value += 1
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(try requestIDs(), [77_420, 77_421])
        clock.setDate(fixture.request.admissionDeadline)
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(try requestIDs(), [77_420, 77_421])
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(ExtensionBridge.responseExpiry))
        uptime.value += ExtensionBridge.responseExpiry
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(try requestIDs(), [77_421])
        live.releaseLease()
        uptime.value += horizon
        await bridge.performMaintenance()
        XCTAssertEqual(try requestIDs(), [])
    }

    @MainActor
    func testExpiredEthereumNonceRetainsLiveDispatchDuringUnrelatedReservation() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 76_250)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon + 1
        clock.setDate(clock.date.addingTimeInterval(ExtensionRequestStoreFiles.ethereumNonceHorizon + 1))
        guard case .authorized(let other) = try await authorizeAutomaticNonce("0x1", id: 76_251) else {
            return XCTFail("An unrelated nonce should remain available")
        }
        other.releaseLease()
        let conflict = try await authorizeAutomaticNonce("0x0", id: 76_252)
        XCTAssertEqual(conflict, .nonceConflict)

        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
        XCTAssertEqual(completed, .persisted)
        XCTAssertEqual(sender.calls, 1)
        let afterCompletion = try await authorizeAutomaticNonce("0x0", id: 76_253)
        XCTAssertEqual(afterCompletion, .nonceConflict)
    }

    @MainActor
    func testUnknownBroadcastDeliversOnlyTheVerifiedHashWhenTheProfileIsCorrupt() async throws {
        let fixture = try makeTransactionFixture(id: 78_835)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let corrupt = Data([0xff])
        try corrupt.write(to: defaultProfileURL, options: .atomic)
        let key = fixture.request.configurationKey
        let access = NativeRequestContext.ResponseAccess.document(document)
        let poller = pollerForMissingTransfer(bridge)
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: access)
        else { return XCTFail("A live broadcaster can still settle") }
        execution.releaseLease()
        let expected = execution.recoveryResponse.json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, access: access)
            else { return XCTFail("The original document should receive the journal's broadcast hash") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        }
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 78_836))
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: .document(foreign))
        else { return XCTFail("A different document cannot recover this receipt") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), corrupt)
    }

    @MainActor
    func testMissingAdmissionPollStartsNonceHoldOnceAfterBroadcasterExits() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 78_831)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
        XCTAssertNotNil(sent)

        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let broadcasting = try Data(contentsOf: journal)
        let key = fixture.request.configurationKey
        let access = NativeRequestContext.ResponseAccess.document(document)
        let poller = pollerForMissingTransfer(bridge)
        uptime.value += horizon + 1
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, access: access)
        else { return XCTFail("The live broadcaster still owns the nonce") }
        execution.releaseLease()
        guard case .missing = await poller.poll(handle: handle, configurationKey: "https://other.example", maintenance: .none, access: access)
        else { return XCTFail("Another origin cannot observe the broadcast") }
        XCTAssertEqual(try Data(contentsOf: journal), broadcasting)
        guard case .response(let first) = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, access: access)
        else { return XCTFail("The original document must recover the broadcast outcome") }
        XCTAssertEqual(first["response"] as? NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)

        uptime.value += horizon - 1
        bridge = makeNonceReservationBridge(uptime: uptime)
        let restarted = pollerForMissingTransfer(bridge)
        guard case .response(let repeated) = await restarted.poll(handle: handle, configurationKey: key, maintenance: .interactive, access: access)
        else { return XCTFail("The document must still recover its response after restart") }
        XCTAssertEqual(repeated["response"] as? NSDictionary, first["response"] as? NSDictionary)
        let blocked = try await authorizeAutomaticNonce("0x0", id: 78_832)
        XCTAssertEqual(blocked, .nonceConflict)
        uptime.value += 1
        guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x0", id: 78_833) else {
            return XCTFail("The automatic nonce must be reusable one hold after the first journal delivery")
        }
        permit.releaseLease()
    }

    @MainActor
    func testCrashAfterDelayedBroadcastProtectsNonceFromFirstObservationOfLostOwner() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, corrupt) in [false, true].enumerated() {
            let id = 76_360 + index * 5
            let nonce = String.hex(index, withPrefix: true)
            bridge = makeNonceReservationBridge(uptime: uptime)
            let fixture = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            if corrupt {
                try Data([0xff]).write(to: url)
                let first = try await authorizeAutomaticNonce(nonce, id: id + 1)
                XCTAssertEqual(first, .retryablePersistenceFailure)
            }

            uptime.value += horizon + 1
            clock.setDate(clock.date.addingTimeInterval(horizon + 1))
            let sender = StorageBroadcastSender()
            let broadcast = try XCTUnwrap(execution.broadcast)
            let dispatch = try XCTUnwrap(execution.dispatch)
            let result = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            XCTAssertNotNil(result)
            let journalReads = LockedTestValue(0)
            let releaseUptime = uptime.value + 30
            let observer = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: { uptime.value }, configureIO: { io in
                let read = io.readSnapshot
                io.readSnapshot = { file, limit in
                    if file == url, journalReads.increment() == 1 {
                        uptime.value = releaseUptime
                        execution.releaseLease()
                    }
                    return read(file, limit)
                }
            })
            await observer.performMaintenance(profileIdentifier: nil)
            XCTAssertEqual(uptime.value, releaseUptime)
            bridge = makeNonceReservationBridge(uptime: uptime)

            let recovery = execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary
            if corrupt {
                guard case .unavailable = await bridge.load(handle: handle) else {
                    return XCTFail("Broadcast recovery must wait for the nonce quarantine")
                }
            } else {
                let delivery = try await deliveredAuthority(handle)
                XCTAssertEqual(delivery.response as NSDictionary, recovery)
            }
            let expected: ExtensionBridge.AuthorizeExecutionResult = corrupt ? .retryablePersistenceFailure : .nonceConflict
            uptime.value += horizon - 1
            bridge = makeNonceReservationBridge(uptime: uptime)
            if corrupt {
                guard case .unavailable = await bridge.load(handle: handle) else {
                    return XCTFail("The original broadcast must remain deferred after restart")
                }
            }
            let beforeExpiry = try await authorizeAutomaticNonce(nonce, id: id + 3)
            XCTAssertEqual(beforeExpiry, expected)
            uptime.value += 1
            if corrupt {
                let delivery = try await deliveredAuthority(handle)
                XCTAssertEqual(delivery.response as NSDictionary, recovery)
            }
            guard case .authorized(let permit) = try await authorizeAutomaticNonce(nonce, id: id + 4) else {
                return XCTFail("The hold must expire once after the lost owner was first observed")
            }
            permit.releaseLease()
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    func testSubmittedNonceReservationsSurviveClockJumpsUntilElapsedUptimeExpires() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        for (index, reboot) in [false, true].enumerated() {
            let id = 76_310 + index * 6
            let nonce = String.hex(index, withPrefix: true)
            let oldClock = clock.date
            uptime.value = 100
            bridge = makeNonceReservationBridge(uptime: uptime)
            let fixture = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            if reboot { sender.ethereumOutcome = .submissionUnknown(.ethereum(.transport)) }
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            uptime.value = 110
            let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
            XCTAssertEqual(completed, .persisted)

            clock.setDate(oldClock.addingTimeInterval(-86_400))
            let early = try await authorizeAutomaticNonce(nonce, id: id + 1)
            XCTAssertEqual(early, .nonceConflict)
            clock.setDate(oldClock.addingTimeInterval(86_400))
            bridge = makeNonceReservationBridge(uptime: uptime)
            let baseline: TimeInterval = reboot ? 0 : 110
            uptime.value = baseline + 2
            let late = try await authorizeAutomaticNonce(nonce, id: id + 2)
            XCTAssertEqual(late, .nonceConflict)
            guard case .authorized(let other) = try await authorizeAutomaticNonce("0xff", id: id + 3) else {
                return XCTFail("An unrelated nonce should remain available")
            }
            other.releaseLease()
            uptime.value = baseline + horizon - 1
            let beforeExpiry = try await authorizeAutomaticNonce(nonce, id: id + 4)
            XCTAssertEqual(beforeExpiry, .nonceConflict)
            uptime.value = baseline + horizon
            guard case .authorized(let expired) = try await authorizeAutomaticNonce(nonce, id: id + 5) else {
                return XCTFail("A nonce should become available after its full protection window")
            }
            expired.releaseLease()
        }
    }

    @MainActor
    private func authorizeAutomaticNonce(_ nonce: String, id: Int) async throws -> ExtensionBridge.AuthorizeExecutionResult {
        let profile = UUID()
        let fixture = try makeTransactionFixture(id: id, profileIdentifier: profile)
        let admission = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)
        if case .unavailable = admission { return .retryablePersistenceFailure }
        let handle = try accepted(admission).handle
        let result = await bridge.claim(handle: handle)
        if case .unavailable = result { return .retryablePersistenceFailure }
        let claim = try approvalClaim(result)
        XCTAssertTrue(claim.adoptForExecution())
        return try await bridge.authorize(claim: claim, approval: reviewedApproval(claim, automaticNonce: nonce))
    }

    func testInterruptedNonceBootstrapRecoversBeforeAndAfterIndexPublication() async throws {
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let marker = index.deletingPathExtension().appendingPathExtension("sha256")
        let witness = index.deletingPathExtension().appendingPathExtension("used")
        let key = "https://wallet.example"
        let writes = LockedTestValue([(URL, Data)]())
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                if url == index || url == marker || url == witness { writes.withValue { $0.append((url, data)) } }
            }
        })
        guard case .snapshot(let initial) = await writer.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected initial authority")
        }
        let stages = writes.value
        guard stages.map({ $0.0 }) == [marker, index, witness, marker] else { return XCTFail("Expected both digests to seal the journal") }
        let original = try XCTUnwrap(initial.version.ethereumNonceEpoch)
        XCTAssertEqual(stages[2].1, Data(SHA256.hash(data: stages[1].1)))

        try stages[0].1.write(to: marker, options: .atomic)
        try FileManager.default.removeItem(at: index)
        try FileManager.default.removeItem(at: witness)
        guard case .snapshot(let bootstrap) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected to resume an interrupted initial publication")
        }
        XCTAssertNotNil(bootstrap.version.ethereumNonceEpoch)
        XCTAssertNotEqual(bootstrap.version.ethereumNonceEpoch, original)
        let bootstrapped = try Data(contentsOf: index)
        XCTAssertTrue(try nonceReservations(in: bootstrapped).isEmpty)
        XCTAssertEqual(try Data(contentsOf: marker), Data(SHA256.hash(data: bootstrapped)))

        try stages[0].1.write(to: marker, options: .atomic)
        try stages[1].1.write(to: index, options: .atomic)
        try FileManager.default.removeItem(at: witness)
        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .snapshot(let recovered) = await restarted.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected to seal the published initial index")
        }
        XCTAssertEqual(recovered.version.ethereumNonceEpoch, original)
        XCTAssertEqual(try Data(contentsOf: marker), stages[3].1)
        XCTAssertEqual(try Data(contentsOf: witness), stages[2].1)
    }

    @MainActor
    func testInterruptedNonceUpdateRecoversOnlyTheMatchingIndexAndSealsIt() async throws {
        let fixture = try makeTransactionFixture(id: 78_220)
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let previousEpoch = try XCTUnwrap(fixture.ingress.authority.ethereumNonceEpoch)
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let marker = index.deletingPathExtension().appendingPathExtension("sha256")
        let before = try Data(contentsOf: index)
        let markerWrites = LockedTestValue([Data]())
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                if url == marker { markerWrites.withValue { $0.append(data) } }
            }
        })
        XCTAssertTrue(claim.adoptForExecution())
        guard case .authorized(let permit) = await writer.authorize(claim: claim, approval: try reviewedApproval(claim, automaticNonce: "0x1"))
        else { return XCTFail("Expected reservation") }
        defer { permit.releaseLease() }
        let after = try Data(contentsOf: index)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(markerWrites.value.count, 2)
        let pending = try XCTUnwrap(markerWrites.value.first)

        let observer = ExtensionRequestStoreFiles(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(messages: .testingEnglish))
        let witness = index.deletingPathExtension().appendingPathExtension("used")
        for (state, witnessedState) in [(before, before), (after, before), (after, after)] {
            try Data(SHA256.hash(data: witnessedState)).write(to: witness, options: .atomic)
            try pending.write(to: marker, options: .atomic)
            try state.write(to: index, options: .atomic)
            let observation = try observer.withRequiredLock { try observer.observedNonceJournalLocked() }
            XCTAssertEqual(observation.data, state)
            XCTAssertEqual(observation.witnessed, state == witnessedState)
            XCTAssertEqual(try Data(contentsOf: marker), pending)
            let failedRecovery = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let base = io
                io.replace = { data, url in
                    if state == before, url == marker { throw Failure.injectedWrite }
                    try base.replace(data, url)
                }
                io.synchronizePublishedFile = { url in
                    if state == after, url == index { throw Failure.injectedWrite }
                    try base.synchronizePublishedFile(url)
                }
            })
            guard case .snapshot(let incomplete) = await failedRecovery.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
                return XCTFail("Expected permissions to remain readable during checksum recovery")
            }
            XCTAssertNil(incomplete.version.ethereumNonceEpoch)
            XCTAssertEqual(try Data(contentsOf: marker), pending)
            guard case .snapshot(let recovered) = await writer.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
                return XCTFail("Expected to recover each interrupted publication")
            }
            XCTAssertEqual(recovered.version.ethereumNonceEpoch, previousEpoch)
            XCTAssertEqual(try Data(contentsOf: index), state)
            XCTAssertEqual(try Data(contentsOf: marker), Data(SHA256.hash(data: state)))
            if state == after { XCTAssertEqual(try Data(contentsOf: witness), Data(SHA256.hash(data: after))) }
        }
        guard case .snapshot = await writer.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected a warm configuration cache")
        }
        try before.write(to: index, options: .atomic)
        guard case .snapshot(let quarantined) = await writer.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected permissions to remain readable during quarantine")
        }
        XCTAssertNotNil(quarantined.version.ethereumNonceEpoch)
        XCTAssertNotEqual(quarantined.version.ethereumNonceEpoch, previousEpoch)
        var unrelated = try XCTUnwrap(PropertyListSerialization.propertyList(from: after, format: nil) as? [String: Any])
        unrelated["issuanceGeneration"] = 5
        try pending.write(to: marker, options: .atomic)
        try PropertyListSerialization.data(fromPropertyList: unrelated, format: .binary, options: 0).write(to: index, options: .atomic)
        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .snapshot(let corrupted) = await restarted.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected quarantine for a file matching neither transition digest")
        }
        XCTAssertNotNil(corrupted.version.ethereumNonceEpoch)
        XCTAssertNotEqual(corrupted.version.ethereumNonceEpoch, previousEpoch)
    }

    @MainActor
    func testCoherentEarlierNonceIndexCannotReleaseASubmittedNonce() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let marker = index.deletingPathExtension().appendingPathExtension("sha256")
        for (offset, complete) in [false, true].enumerated() {
            let id = 78_230 + offset * 3
            let nonce = String.hex(offset, withPrefix: true)
            let profileID = UUID()
            let fixture = try makeTransactionFixture(id: id, profileIdentifier: profileID)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileID)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            var previous = try Data(contentsOf: index)
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            if complete { previous = try Data(contentsOf: index) }
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
            let result = try XCTUnwrap(sent)
            if complete {
                let completion = await completeReviewedExecution(execution, result: result)
                XCTAssertEqual(completion, .persisted)
            } else {
                execution.releaseLease()
            }

            try previous.write(to: index, options: .atomic)
            try Data(SHA256.hash(data: previous)).write(to: marker, options: .atomic)
            bridge = makeNonceReservationBridge(uptime: uptime)
            let competing = try await authorizeAutomaticNonce(nonce, id: id + 1)
            XCTAssertEqual(competing, .retryablePersistenceFailure)
            uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon
            await bridge.performMaintenance(profileIdentifier: profileID)
            guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("The transfer returned to review") }
            let delivery = try await deliveredAuthority(handle)
            let expected = complete ? try XCTUnwrap(result.response(for: execution.permit)) : execution.recoveryResponse
            XCTAssertEqual(delivery.response as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
            guard case .authorized(let next) = try await authorizeAutomaticNonce(nonce, id: id + 2) else {
                return XCTFail("Independent transfers should resume after quarantine")
            }
            next.releaseLease()
        }
    }

    func testMissingNonceWitnessInvalidatesACachedEpoch() async throws {
        let key = "https://wallet.example"
        guard case .snapshot(let original) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil),
              case .snapshot = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected a warm authority snapshot")
        }
        try FileManager.default.removeItem(at: rootURL.appendingPathComponent("ethereum-nonce-reservations.used"))
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Permissions should remain readable")
        }
        XCTAssertNotNil(current.version.ethereumNonceEpoch)
        XCTAssertNotEqual(current.version.ethereumNonceEpoch, original.version.ethereumNonceEpoch)
    }

    @MainActor
    func testConfigurationStartsNonceQuarantineWithoutPendingRequestsAndPreservesItsHorizon() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let key = "https://wallet.example"
        let before = try makeTransactionFixture(id: 78_221)
        let index = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        try Data([0xff]).write(to: index)
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Configuration should start recovery without an Ethereum admission")
        }
        let stamp = try XCTUnwrap(current.version.ethereumNonceEpoch)
        XCTAssertNotEqual(stamp, before.ingress.authority.ethereumNonceEpoch)
        let quarantine = try Data(contentsOf: index)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, systemUptime: { uptime.value + 2 * horizon })
        guard case .snapshot(let observed) = await observer.configurationSnapshot(configurationKey: key, profileIdentifier: nil) else {
            return XCTFail("Expected the verified quarantine epoch")
        }
        XCTAssertEqual(observed.version.ethereumNonceEpoch, stamp)
        XCTAssertEqual(try Data(contentsOf: index), quarantine)
        let fresh = try makeTransactionFixture(id: 78_222)
        XCTAssertEqual(fresh.ingress.authority.ethereumNonceEpoch, stamp)
        uptime.value += horizon - 1
        guard case .unavailable = await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil) else {
            return XCTFail("Configuration reads must preserve the full quarantine")
        }
        uptime.value += 1
        let admission = try accepted(await bridge.enqueue(ingress: fresh.ingress, profileIdentifier: nil))
        XCTAssertEqual(admission.admissionKind, .new)
    }

    @MainActor
    func testFailedEthereumNonceReservationWritePreventsAuthorization() async throws {
        let fixture = try makeTransactionFixture(id: 76_205)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try reviewedApproval(claim, automaticNonce: "0x0")
        for name in ["ethereum-nonce-reservations.used", "ethereum-nonce-reservations.state", "ethereum-nonce-reservations.sha256"] {
            let destination = rootURL.appendingPathComponent(name)
            let writes = LockedTestValue(0)
            let failing = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                    guard url == destination else { return try baseIO.replace(data, url) }
                    writes.withValue { $0 += 1 }
                    throw Failure.injectedWrite
                }
            })
            let result = await failing.authorize(claim: claim, approval: approval)
            XCTAssertEqual(result, .retryablePersistenceFailure)
            XCTAssertEqual(writes.value, 1)
        }
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval) else {
            return XCTFail("A failed reservation write must leave the claim and consent available")
        }
        permit.releaseLease()
    }

    @MainActor
    func testEthereumDispatchRequiresADurableNonceCheckpoint() async throws {
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, scenario) in [(false, false), (false, true), (true, true)].enumerated() {
            let (publishBeforeFailure, persistentFailure) = scenario
            let id = 76_260 + index * 2
            let nonce = String.hex(index, withPrefix: true)
            let fixture = try makeTransactionFixture(id: id)
            let beforeAdmission = try Data(contentsOf: defaultProfileURL)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let pending = try Data(contentsOf: defaultProfileURL)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: nonce)
            let failures = LockedTestValue(0)
            let failing = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let baseIO = io
                io.replace = { data, destination in
                    guard destination == url, persistentFailure || failures.increment() == 1 else { return try baseIO.replace(data, destination) }
                    if publishBeforeFailure { try baseIO.replace(data, destination) }
                    throw Failure.injectedWrite
                }
            })
            let broadcast = try XCTUnwrap(execution.broadcast)
            let checkpoint = await failing.prepareBroadcast(permit: execution.permit, broadcast: broadcast)
            XCTAssertEqual(checkpoint, persistentFailure ? .retryablePersistenceFailure : .notSubmitted)
            execution.releaseLease()
            if persistentFailure && !publishBeforeFailure {
                guard case .unavailable = await failing.load(handle: handle) else {
                    return XCTFail("A final rejection must wait until the journal can preserve it")
                }
            }
            let delivered = try await deliveredAuthority(handle)
            if publishBeforeFailure {
                XCTAssertEqual(delivered.response as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            } else {
                let error = try XCTUnwrap(delivered.response["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
                XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
                XCTAssertNil(error["data"])
                XCTAssertEqual(delivered.response["approvalCommitted"] as? Bool, true)
                let retried = await bridge.prepareBroadcast(permit: execution.permit, broadcast: broadcast)
                XCTAssertEqual(retried, .ownershipLost)
                try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
                guard case .submissionRejected = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
                    return XCTFail("A terminal attempt must not receive another handle")
                }
                try pending.write(to: defaultProfileURL, options: .atomic)
                guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("The original approval reopened") }
                let restored = try await deliveredAuthority(handle)
                XCTAssertEqual(restored.response as NSDictionary, delivered.response as NSDictionary)
            }
            let next = try await authorizeAutomaticNonce(nonce, id: id + 1)
            if publishBeforeFailure {
                XCTAssertEqual(next, .nonceConflict)
            } else {
                guard case .authorized(let permit) = next else { return XCTFail("No dispatch permit was issued") }
                permit.releaseLease()
            }
        }
    }

    @MainActor
    func testCorruptEthereumNonceIndexWithOldModificationDateStartsFullUptimeQuarantine() async throws {
        let uptime = LockedTestValue<TimeInterval>(1)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        try Data([0xff, 0x00]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: clock.date], ofItemAtPath: url.path)
        clock.setDate(clock.date.addingTimeInterval(86_400))
        let blocked = try await authorizeAutomaticNonce("0x0", id: 76_340)
        XCTAssertEqual(blocked, .retryablePersistenceFailure)
        let firstQuarantine = try Data(contentsOf: url)
        bridge = makeNonceReservationBridge(uptime: uptime)
        uptime.value += horizon - 1
        let beforeExpiry = try await authorizeAutomaticNonce("0x0", id: 76_341)
        XCTAssertEqual(beforeExpiry, .retryablePersistenceFailure)
        uptime.value += 1
        guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x0", id: 76_342) else {
            return XCTFail("A fresh reservation should succeed after the full quarantine")
        }
        permit.releaseLease()
        try firstQuarantine.write(to: url)
        let rolledBack = try await authorizeAutomaticNonce("0x0", id: 76_343)
        XCTAssertEqual(rolledBack, .retryablePersistenceFailure)
    }

    @MainActor
    func testFutureDatedCorruptNonceIndexWaitsOneHorizonAcrossRestartAndForLiveClaims() async throws {
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        let uptime = LockedTestValue<TimeInterval>(5_000)
        bridge = makeNonceReservationBridge(uptime: uptime)
        for (index, size) in [2, 2 * 1_024 * 1_024 + 1].enumerated() {
            let start = clock.date
            let startUptime = uptime.value
            let id = 76_280 + index * 5
            try Data(repeating: 0xff, count: size).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(86_400)], ofItemAtPath: url.path)
            let first = try await authorizeAutomaticNonce("0x1", id: id)
            XCTAssertEqual(first, .retryablePersistenceFailure)

            bridge = makeNonceReservationBridge(uptime: uptime)
            uptime.value = startUptime + horizon - 1
            clock.setDate(start.addingTimeInterval(horizon - 1))
            let beforeExpiry = try await authorizeAutomaticNonce("0x1", id: id + 1)
            XCTAssertEqual(beforeExpiry, .retryablePersistenceFailure)

            let fixture = try makeFixture(id: id + 2)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let live = try approvalClaim(await bridge.claim(handle: handle))
            uptime.value = startUptime + horizon + 1
            clock.setDate(start.addingTimeInterval(horizon + 1))
            let whileHeld = try await authorizeAutomaticNonce("0x1", id: id + 3)
            XCTAssertEqual(whileHeld, .retryablePersistenceFailure)
            live.releaseUnapproved()
            guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x1", id: id + 4) else {
                return XCTFail("An expired quarantine with no competing owner should allow authorization")
            }
            permit.releaseLease()
        }
    }

    @MainActor
    func testExpiredQuarantineNeverReopensARolledBackTransferAfterOwnerExit() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, deadlineStillOpen) in [false, true].enumerated() {
            bridge = makeNonceReservationBridge(uptime: uptime)
            let profile = UUID()
            let fixture = try makeTransactionFixture(id: 78_100 + index, profileIdentifier: profile)
            guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile)).handle
            let url = profileURL(profile)
            let pending = try Data(contentsOf: url)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let checkpoint = try Data(contentsOf: url)
            let sender = StorageBroadcastSender()
            let broadcast = try XCTUnwrap(execution.broadcast)
            let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            XCTAssertNotNil(sent)
            execution.releaseLease()

            try pending.write(to: url, options: .atomic)
            try Data([0xff]).write(to: indexURL)
            guard case .unavailable = await bridge.load(handle: handle) else { return XCTFail("Expected quarantine") }
            uptime.value += ExtensionRequestStoreFiles.ethereumNonceHorizon + 1
            clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(deadlineStillOpen ? -1 : 1))
            bridge = makeNonceReservationBridge(uptime: uptime)
            await bridge.performMaintenance(profileIdentifier: UUID())
            guard case .authorized(let fresh) = try await authorizeAutomaticNonce("0x0", id: 78_110 + index) else {
                return XCTFail("A fresh request should be able to reuse the nonce after quarantine")
            }
            fresh.releaseLease()
            let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertTrue(try lock.tryAcquire())
            let (_, poller) = unavailableLedgerPoller()
            let live = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .none, access: .document(document))
            lock.release()
            guard case .pending = live else { return XCTFail("Polling must wait while the restored request has a live owner") }
            try await assertUnknownReceiptAfterProfileRestore(execution: execution, document: document, checkpoint: checkpoint, pending: pending)
            guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("A prior transfer cannot be reapproved") }
            let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profile))
            XCTAssertEqual(replay.handle, handle)
            XCTAssertFalse(replay.approvalRequired)
            let delivery = try await deliveredAuthority(handle)
            let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
            XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.transactionSubmissionUnknownWithoutID])
            XCTAssertNil(error["data"])
            XCTAssertEqual(sender.calls, 1)
        }
    }

    @MainActor
    func testCorruptNonceQuarantineSurvivesWallClockReboundAndReboot() async throws {
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let horizon = ExtensionRequestStoreFiles.ethereumNonceHorizon
        let uptime = LockedTestValue<TimeInterval>(100)
        for (index, reboot) in [false, true].enumerated() {
            uptime.value = 100
            bridge = makeNonceReservationBridge(uptime: uptime)
            let id = 76_300 + index * 3
            let originalTime = clock.date.addingTimeInterval(86_400)
            try Data([0xff]).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: originalTime], ofItemAtPath: url.path)
            let blocked = try await authorizeAutomaticNonce("0x1", id: id)
            XCTAssertEqual(blocked, .retryablePersistenceFailure)

            clock.setDate(originalTime)
            let baseline: TimeInterval = reboot ? 0 : 100
            uptime.value = baseline + 2
            bridge = makeNonceReservationBridge(uptime: uptime)
            let afterCorrection = try await authorizeAutomaticNonce("0x1", id: id + 1)
            XCTAssertEqual(afterCorrection, .retryablePersistenceFailure)
            uptime.value = baseline + horizon + 1
            guard case .authorized(let permit) = try await authorizeAutomaticNonce("0x1", id: id + 2) else {
                return XCTFail("A full horizon of elapsed uptime should allow recovery")
            }
            permit.releaseLease()
        }
    }

    private func nonceReservations(in data: Data) throws -> [[String: Any]] {
        let index = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(index["reservations"] as? [[String: Any]])
    }

    private func makeNonceReservationBridge(uptime: LockedTestValue<TimeInterval>) -> ExtensionBridge {
        configurationUptime = { uptime.value }
        return makeBridge(clock: { [clock = clock!] in clock.date })
    }

    @MainActor
    func testFutureDatedCorruptNonceIndexLeavesLinkedFilesUntouched() async throws {
        let files = FileManager.default
        let url = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let target = rootURL.appendingPathComponent("independent-file")
        let contents = Data([0xff, 0x00])
        try contents.write(to: target)
        let future = clock.date.addingTimeInterval(86_400)
        try files.setAttributes([.modificationDate: future], ofItemAtPath: target.path)
        for symbolic in [true, false] {
            if symbolic { try files.createSymbolicLink(at: url, withDestinationURL: target) }
            else { try files.linkItem(at: target, to: url) }
            let result = try await authorizeAutomaticNonce("0x1", id: symbolic ? 76_290 : 76_291)
            XCTAssertEqual(result, .retryablePersistenceFailure)
            XCTAssertEqual(try Data(contentsOf: url), contents)
            XCTAssertEqual(try Data(contentsOf: target), contents)
            XCTAssertEqual(try files.attributesOfItem(atPath: target.path)[.modificationDate] as? Date, future)
            try files.removeItem(at: url)
        }
    }

    @MainActor
    func testAutomaticEthereumNonceRemainsAvailableOnlyWhenPreviousSubmissionIsRuledOut() async throws {
        let outcomes: [BroadcastResult?] = [nil, .notSubmitted(.ethereum(.rpc(.notSubmitted))),
            .rejected(.ethereum(.rpc(.serverError(-32_000, "invalid sender")))),
            .submissionUnknown(.ethereum(.transport))]
        for (index, outcome) in outcomes.enumerated() {
            let nonce = String.hex(index, withPrefix: true)
            let first = try makeTransactionFixture(id: 76_220 + index * 2, host: "first-\(index).example")
            let second = try makeTransactionFixture(id: 76_221 + index * 2, host: "second-\(index).example")
            let firstHandle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
            let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: nil)).handle
            let firstClaim = try approvalClaim(await bridge.claim(handle: firstHandle))
            let execution = try await reviewedExecution(firstClaim, automaticNonce: nonce)
            if let outcome {
                let checkpoint = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(checkpoint, .persisted)
                let sender = StorageBroadcastSender()
                sender.ethereumOutcome = outcome
                let broadcast = try XCTUnwrap(execution.broadcast)
                let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
                let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
                XCTAssertEqual(completed, .persisted)
            } else {
                let abandoned = await bridge.abandon(permit: execution.permit)
                XCTAssertEqual(abandoned, .persisted)
            }
            var profile = try storedProfile()
            let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
            profile["records"] = records.filter { $0["id"] as? Int != firstHandle.id }
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: defaultProfileURL, options: .atomic)
            guard case .missing = await bridge.load(handle: firstHandle) else { return XCTFail("Owner record was retained") }
            let secondClaim = try approvalClaim(await bridge.claim(handle: secondHandle))
            XCTAssertTrue(secondClaim.adoptForExecution())
            let secondApproval = try reviewedApproval(secondClaim, automaticNonce: nonce)
            let result = await bridge.authorize(claim: secondClaim, approval: secondApproval)
            if case .submissionUnknown? = outcome {
                XCTAssertEqual(result, .nonceConflict)
                let next = try reviewedApproval(secondClaim, automaticNonce: "0x100")
                guard case .authorized(let permit) = await bridge.authorize(claim: secondClaim, approval: next) else {
                    return XCTFail("A different pending nonce is independent")
                }
                permit.releaseLease()
            } else {
                guard case .authorized(let permit) = result else { return XCTFail("Expected a reusable nonce") }
                permit.releaseLease()
            }
        }
    }

    @MainActor
    func testAmbiguousRPCBroadcastFailurePersistsTransactionHashWithoutReapproval() async throws {
        let fixture = try makeTransactionFixture(id: 85)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try XCTUnwrap(execution.broadcast)
        guard case .ethereum(let signed, _, _) = broadcast.transaction else {
            return XCTFail("Expected Ethereum broadcast")
        }
        let hash = try XCTUnwrap(EthereumSigner.transactionHash(signedTransaction: signed))
        let sender = StorageBroadcastSender()
        sender.ethereumOutcome = .submissionUnknown(.ethereum(.rpc(.serverError(
            -32_603, "all upstream attempts failed", dataJSON: #"{"reason":"timeout"}"#
        ))))
        let dispatched = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let completion = await completeReviewedExecution(execution, result: try XCTUnwrap(dispatched))
        XCTAssertEqual(completion, .persisted)
        XCTAssertEqual(sender.calls, 1)

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let delivered = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        let error = try XCTUnwrap(delivered["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
        XCTAssertEqual(error["message"] as? String,
            AuthorityMessages.testingEnglish[.transactionSubmissionStatusUnknown] + "\n\nall upstream attempts failed")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["transactionHash"] as? String, hash)
        XCTAssertEqual(data["rpcError"] as? NSDictionary,
            ["code": -32_603, "message": "all upstream attempts failed", "data": ["reason": "timeout"]] as NSDictionary)
        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        let repeated = try accepted(await observer.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(repeated.handle, handle)
        XCTAssertFalse(repeated.approvalRequired)
    }

    @MainActor
    func testBroadcastRejectionPreservesFullRangeRPCErrorCodes() async throws {
        for (index, code) in [9_007_199_254_740_992, -9_007_199_254_740_992, Int.min, Int.max].enumerated() {
            let fixture = try makeTransactionFixture(id: 80 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(code, "Rejected", dataJSON: #"{"reason":"custom"}"#))))
            let dispatched = await execution.broadcast?.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let rejection = try XCTUnwrap(dispatched)
            let completion = await completeReviewedExecution(execution, result: rejection)
            XCTAssertEqual(completion, .persisted)
            XCTAssertEqual(sender.calls, 1)
            let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            ))
            let error = try XCTUnwrap(delivered["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, code)
            XCTAssertEqual(error["message"] as? String, "Rejected")
            XCTAssertEqual(error["data"] as? [String: String], ["reason": "custom"])
            XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        }
    }

    @MainActor
    func testOversizedBroadcastRejectionPersistsCodeWithoutRecoveryHash() async throws {
        let diagnostics: [(String, String?)] = [
            (String(repeating: "x", count: 300_000), nil),
            ("invalid params", "{\"detail\":\"" + String(repeating: "x", count: 300_000) + "\"}"),
            (String(repeating: "\u{0000}", count: 50_000), nil),
        ]
        for (index, diagnostic) in diagnostics.enumerated() {
            let fixture = try makeTransactionFixture(id: 81_000 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            let checkpoint = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(checkpoint, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(
                -32_602, diagnostic.0, dataJSON: diagnostic.1
            ))))
            let dispatched = await execution.broadcast?.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let rejection = try XCTUnwrap(dispatched)
            XCTAssertNil(ExtensionResponseEncoder(messages: .testingEnglish).exactResponseData(
                try XCTUnwrap(rejection.response(for: execution.permit))
            ))
            let completion = await completeReviewedExecution(execution, result: rejection)
            XCTAssertEqual(completion, .persisted)
            XCTAssertEqual(sender.calls, 1)

            let observer = makeBridge(clock: { [clock = clock!] in clock.date })
            let delivered = try responseJSON(await observer.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            ))
            let error = try XCTUnwrap(delivered["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32_602)
            XCTAssertEqual(error["message"] as? String, AuthorityMessages.testingEnglish[.failedToSend])
            XCTAssertNil(error["data"])
            XCTAssertNil(delivered["result"])
            XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
            let repeated = try accepted(await observer.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertEqual(repeated.handle, handle)
            XCTAssertFalse(repeated.approvalRequired)
        }
    }

    @MainActor
    func testNestedResponseDeliveryPreservesBoundaryAndDrainsCompletedQueue() async throws {
        for (index, scenario) in [(61, false), (62, false), (61, true), (62, true)].enumerated() {
            let (depth, broadcast) = scenario
            let fixture = try makeTransactionFixture(id: 75_000 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            let payload = String(repeating: "{\"value\":", count: depth) + "null" + String(repeating: "}", count: depth)
            let result = try XCTUnwrap(ApprovedCompletion.failure(.init(message: "Rejected", code: -32_000, context: .dataJSON(payload)), permit: execution.permit))
            let response = try XCTUnwrap(result.response(for: execution.permit))
            XCTAssertEqual(ExtensionResponseEncoder(messages: .testingEnglish).exactResponseData(response) != nil, depth == 61)
            if broadcast {
                let prepared = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(prepared, .persisted)
            }
            let completion = await completeReviewedExecution(execution, result: result)
            XCTAssertEqual(completion, .persisted)
            let observer = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .response(let envelope) = await observer.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            ) else { return XCTFail("Expected durable response delivery") }
            let wire = try XCTUnwrap(WireProtocol.object(.nativeDelivery, value: envelope.json))
            let delivered = try XCTUnwrap(wire.json["response"] as? [String: Any])
            XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
            if depth == 61 || broadcast {
                let expected = depth == 61 ? response : execution.recoveryResponse
                XCTAssertEqual(ExtensionBridge.payloadData(delivered, options: [.sortedKeys]), ExtensionBridge.payloadData(expected.json(messages: .testingEnglish), options: [.sortedKeys]))
            } else {
                let error = try XCTUnwrap(delivered["error"] as? [String: Any])
                XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
                XCTAssertNil(error["data"])
            }
            let acknowledged = await observer.acknowledgeResponse(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
            XCTAssertEqual(acknowledged, .persisted)
            guard case .available(let listed) = await observer.list(profileIdentifier: nil) else { return XCTFail("Expected queue") }
            XCTAssertTrue(listed.isEmpty)
        }
    }

    @MainActor
    func testOversizedBroadcastCompletionPreservesRecoveryResponse() async throws {
        let errors: [EthereumRPCError] = [
            .serverError(-32_603, String(repeating: "x", count: ExtensionBridge.maximumPayloadBytes)),
            .serverError(-32_603, "upstream failure", dataJSON: String(repeating: "[", count: 63) + "null" + String(repeating: "]", count: 63)),
        ]
        for (index, error) in errors.enumerated() {
            let fixture = try makeTransactionFixture(id: 51_000 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            let prepared = await prepareReviewedBroadcast(execution)
            XCTAssertEqual(prepared, .persisted)
            let sender = StorageBroadcastSender()
            sender.ethereumOutcome = .submissionUnknown(.ethereum(.rpc(error)))
            let dispatched = await execution.broadcast?.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
            let oversized = try XCTUnwrap(dispatched)
            let completed = await completeReviewedExecution(execution, result: oversized)
            XCTAssertEqual(completed, .persisted)
            let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            ))
            XCTAssertEqual(delivered as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        }
    }

    @MainActor
    func testOversizedApprovedCompletionPreservesCommittedMarker() async throws {
        let fixture = try makeTransactionFixture(id: 52)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        let oversized = try XCTUnwrap(ApprovedCompletion.failure(.init(
            message: String(repeating: "x", count: ExtensionBridge.maximumPayloadBytes),
            code: ProviderResponseError.internalErrorCode
        ), permit: execution.permit))
        let completed = await completeReviewedExecution(execution, result: oversized)
        XCTAssertEqual(completed, .persisted)
        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertNil((delivered["error"] as? [String: Any])?["data"])
    }

    func testCompletedResponseRemainsReadableUntilExpiryOrEviction() async throws {
        let fixture = try makeFixture(id: 60)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let first = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        let repeated = try responseJSON(await bridge.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(first["result"] as? String, repeated["result"] as? String)
    }

    func testLargeBackwardClockCorrectionNormalizesPendingForListAndEnqueue() async throws {
        let first = try makeFixture(id: 61)
        let firstHandle = try accepted(await bridge.enqueue(
            ingress: first.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(-60 * 60))

        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ), let normalized = snapshots[firstHandle] else {
            return XCTFail("Expected normalized pending request")
        }
        XCTAssertEqual(normalized.createdAt, clock.date)
        _ = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 62, host: "second.example").ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(try firstStoredCreatedAt(), clock.date)
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected normalized profile to remain readable")
        }
    }

    func testBackwardClockCorrectionBoundsPopupClaimsWithoutRenewingAdmission() async throws {
        let elapsed = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: elapsed)
        for (index, lifetime) in [ExtensionBridge.requestTTL, 30].enumerated() {
            let fixture = try makeFixture(id: 640 + index, name: "requestAccounts",
                                          admissionDeadline: clock.date.addingTimeInterval(lifetime))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let corrected = clock.date.addingTimeInterval(-3_600)
            let expiry = corrected.addingTimeInterval(lifetime)
            clock.setDate(corrected)
            guard case .found(let pending) = await bridge.load(handle: handle) else {
                return XCTFail("Expected corrected request")
            }
            XCTAssertEqual(pending.createdAt, corrected)
            XCTAssertEqual(pending.request?.admissionDeadline, fixture.request.admissionDeadline)

            let reopened = makeBridge(clock: { [clock = clock!] in clock.date })
            elapsed.value += lifetime - 1
            clock.setDate(expiry.addingTimeInterval(-1))
            let claim = try approvalClaim(await reopened.claim(handle: handle))
            XCTAssertEqual(claim.executionDeadline, expiry)
            let released = await reopened.abandon(claim: claim)
            XCTAssertEqual(released, .persisted)

            elapsed.value += 1
            clock.setDate(expiry)
            guard case .responded = await bridge.claim(handle: handle) else {
                return XCTFail("A corrected request cannot enter another approval after its bounded lifetime")
            }
            let replay = try accepted(await reopened.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            XCTAssertFalse(replay.approvalRequired)
            let response = try responseJSON(await reopened.prepareResponseDelivery(
                id: handle.id, configurationKey: fixture.request.configurationKey,
                requestToken: handle.requestToken, profileIdentifier: nil, access: .worker
            ))
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
        }
    }

    func testDelayedAdmissionPreservesTheLastSecondAcrossReplayAndRestart() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let uptime = LockedTestValue<TimeInterval>(999)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let original = try makeFixture(id: 650, name: "requestAccounts")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: original.ingress.canonicalData) as? [String: Any])
        testClock.setDate(start.addingTimeInterval(-1))
        raw["approvalWindow"] = ["deadline": Int(start.timeIntervalSince1970 * 1_000), "remaining": 1_000]
        let late = try authorityFixture(raw)
        XCTAssertEqual(late.ingress.canonicalData, original.ingress.canonicalData)
        XCTAssertEqual(late.ingress.fingerprint, original.ingress.fingerprint)
        let admitted = try accepted(await bridge.enqueue(ingress: late.ingress, profileIdentifier: nil))
        XCTAssertTrue(admitted.approvalRequired)

        let reopened = makeBridge(clock: { testClock.date })
        raw["approvalWindow"] = ["deadline": original.request.admissionDeadlineMilliseconds, "remaining": 900_000]
        let retry = try authorityFixture(raw)
        let duplicate = try accepted(await reopened.enqueue(ingress: retry.ingress, profileIdentifier: nil))
        XCTAssertEqual(duplicate.handle, admitted.handle)
        XCTAssertEqual(duplicate.admissionKind, .replay)
        let claim = try approvalClaim(await reopened.claim(handle: admitted.handle))
        XCTAssertLessThanOrEqual(claim.executionDeadline, start)
        XCTAssertEqual(claim.request.admissionDeadline, original.request.admissionDeadline)
        let release = await reopened.abandon(claim: claim)
        XCTAssertEqual(release, .persisted)

        testClock.setDate(start.addingTimeInterval(-3_600))
        uptime.value += 1
        guard case .responded = await bridge.claim(handle: admitted.handle) else {
            return XCTFail("The original elapsed deadline must survive a later rollback")
        }
        let terminal = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
        XCTAssertEqual(terminal.handle, admitted.handle)
        XCTAssertFalse(terminal.approvalRequired)
    }

    func testShorterReplayWindowSurvivesReopenAndCannotBeExtended() async throws {
        enum State: CaseIterable { case queued, delivered, claimed }
        let testClock = try XCTUnwrap(clock)
        let elapsed = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: elapsed)
        for (index, state) in State.allCases.enumerated() {
            let start = testClock.date
            let fixture = try makeFixture(id: 654 + index, name: "requestAccounts",
                                          admissionDeadline: start.addingTimeInterval(30))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = state == .claimed ? try approvalClaim(await bridge.claim(handle: handle)) : nil
            if state == .delivered {
                let result = try await recordNativeDelivery(handle: handle)
                XCTAssertEqual(result, .persisted)
            }
            elapsed.value += 5
            testClock.setDate(start.addingTimeInterval(-40))
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
            let cutoff = testClock.date.addingTimeInterval(10)
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 10_000]
            let retry = try authorityFixture(raw)
            let replay = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            XCTAssertTrue(replay.approvalRequired)
            if let claim {
                let release = await bridge.abandon(claim: claim)
                XCTAssertEqual(release, .persisted)
            }

            let reopened = makeBridge(clock: { testClock.date })
            raw["approvalWindow"] = ["deadline": fixture.request.admissionDeadlineMilliseconds, "remaining": 30_000]
            let longer = try authorityFixture(raw)
            let duplicate = try accepted(await reopened.enqueue(ingress: longer.ingress, profileIdentifier: nil))
            XCTAssertEqual(duplicate.handle, handle)
            guard case .found(let pending) = await reopened.load(handle: handle), case .queued = pending.state else {
                return XCTFail("A shorter positive window must preserve the pending request")
            }
            XCTAssertEqual(pending.nativeDeliveryReceipt != nil, state == .delivered)
            XCTAssertEqual(pending.request?.admissionDeadline, fixture.request.admissionDeadline)
            XCTAssertLessThanOrEqual(try XCTUnwrap(pending.pendingWallDeadline), cutoff)
            if state == .delivered {
                testClock.setDate(cutoff)
            } else {
                elapsed.value += 10
                testClock.setDate(start.addingTimeInterval(-3_600))
            }
            guard case .found(let expired) = await reopened.load(handle: handle), case .responded = expired.state else {
                return XCTFail("The shorter replay must expire on either clock without another poll")
            }
        }
    }

    @MainActor
    func testShortenedReplayBeforeOriginalCreationStillAllowsFreshApproval() async throws {
        for native in [false, true] {
            let start = clock.date
            let fixture = try makeFixture(id: native ? 658 : 657, name: "requestAccounts",
                                          host: native ? "native.example" : "popup.example",
                                          admissionDeadline: start.addingTimeInterval(30))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            clock.setDate(start.addingTimeInterval(-40))
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
            let cutoff = clock.date.addingTimeInterval(10)
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 10_000]
            let retry = try authorityFixture(raw)
            let replay = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(snapshot.createdAt, clock.date)
            let account = authorityTestAccount()
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, accounts: [account])
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    return XCTFail("A fresh native decision was rejected after the clock correction")
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertLessThanOrEqual(claim.executionDeadline, cutoff)
            let resolved = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision, accounts: [account.specificAccount])).get()
            guard claim.adoptForExecution(), case .authorized(let permit) = await bridge.authorize(claim: claim, approval: resolved),
                  permit.consumeExecution(), let completion = ApprovedCompletion.accountSelection(permit: permit) else {
                return XCTFail("A fresh approval should remain valid until the corrected cutoff")
            }
            let result = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(result, .persisted)
        }
    }

    func testRollbackDuringAdmissionCannotRestoreTimeSpentInTransit() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let original = try makeFixture(id: 651, name: "requestAccounts")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: original.ingress.canonicalData) as? [String: Any])
        raw["approvalWindow"] = ["deadline": Int(start.timeIntervalSince1970 * 1_000) + 1_000, "remaining": 1_000]
        testClock.advance(by: 800_000_000)
        let delayed = try authorityFixture(raw)
        let target = defaultProfileURL
        let reads = LockedTestValue(0)
        let store = makeBridge(clock: { testClock.date }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if url == target, reads.increment() == 1 {
                    testClock.advanceUptime(by: 300_000_000)
                    testClock.setDate(start.addingTimeInterval(0.1))
                }
                return data
            }
        })

        guard case .expired = await store.enqueue(ingress: delayed.ingress, profileIdentifier: nil) else {
            return XCTFail("Only 200 ms remained at receipt")
        }
        XCTAssertGreaterThan(reads.value, 0)
        guard case .available(let entries) = await store.list(profileIdentifier: nil) else { return XCTFail("Missing queue") }
        XCTAssertTrue(entries.isEmpty)
    }

    func testDeliveryDelayAndRollbackCannotExtendTheDocumentApprovalWindow() async throws {
        let start = clock.date
        let original = try makeFixture(id: 651, name: "requestAccounts")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: original.ingress.canonicalData) as? [String: Any])
        let cutoff = start.addingTimeInterval(30)
        raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 30_000]
        let delayed = try authorityFixture(raw)
        clock.setDate(cutoff)
        guard case .expired = await bridge.enqueue(ingress: delayed.ingress, profileIdentifier: nil) else {
            return XCTFail("An attempt that expired in transit must not create an approval")
        }
        guard case .available(let entries) = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected an empty queue")
        }
        XCTAssertTrue(entries.isEmpty)

        let next = try makeFixture(id: 652, name: "requestAccounts")
        raw = try XCTUnwrap(JSONSerialization.jsonObject(with: next.ingress.canonicalData) as? [String: Any])
        raw["approvalWindow"] = ["deadline": next.request.admissionDeadlineMilliseconds, "remaining": 30_000]
        let bounded = try authorityFixture(raw)
        clock.setDate(start)
        let admitted = try accepted(await bridge.enqueue(ingress: bounded.ingress, profileIdentifier: nil))
        let claim = try approvalClaim(await bridge.claim(handle: admitted.handle))
        defer { claim.releaseUnapproved() }
        XCTAssertLessThanOrEqual(claim.executionDeadline, cutoff)
    }

    func testSleepCountsTowardApprovalExpiryAfterClockCorrectionAndReopen() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let elapsed = LockedTestValue<TimeInterval>(100)
        let fixture = try makeFixture(id: 653, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let writer = makeBridge(clock: { testClock.date }, systemUptime: { 10 }, continuousTime: { elapsed.value })
        let handle = try accepted(await writer.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        elapsed.value += 45
        testClock.setDate(start.addingTimeInterval(15))
        let reopened = makeBridge(clock: { testClock.date }, systemUptime: { 10 }, continuousTime: { elapsed.value })
        guard case .responded = await reopened.claim(handle: handle) else {
            return XCTFail("Sleep must count toward the original approval deadline")
        }
        let replay = try accepted(await reopened.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
    }

    func testSlowProfileReadCannotRestoreTimeAfterClockCorrection() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let elapsed = LockedTestValue<TimeInterval>(100)
        let target = defaultProfileURL
        let writer = makeBridge(clock: { testClock.date }, continuousTime: { elapsed.value })
        let fixture = try makeFixture(id: 643, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let handle = try accepted(await writer.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        elapsed.value = 101
        testClock.setDate(start.addingTimeInterval(29))
        let reader = makeBridge(clock: { testClock.date }, continuousTime: { elapsed.value }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if url == target {
                    elapsed.value = 103
                    testClock.setDate(start.addingTimeInterval(3))
                }
                return data
            }
        })

        guard case .found(let snapshot) = await reader.load(handle: handle) else { return XCTFail("Missing request") }
        XCTAssertEqual(snapshot.phase, .responded)
        guard case .responded = await writer.claim(handle: handle) else {
            return XCTFail("The last second elapsed during the profile read")
        }
    }

    func testLateAndRepeatedClockCorrectionsCannotRestartThePendingLifetime() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeFixture(id: 643, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        for (elapsed, wallOffset) in [(25, 5), (27, -3600), (29, -7200)] {
            uptime.value = 100 + Double(elapsed)
            testClock.setDate(start.addingTimeInterval(Double(wallOffset)))
            let reader = makeBridge(clock: { testClock.date })
            let claim = try approvalClaim(await reader.claim(handle: handle))
            XCTAssertEqual(claim.executionDeadline, testClock.date.addingTimeInterval(Double(30 - elapsed)))
            let released = await reader.abandon(claim: claim)
            XCTAssertEqual(released, .persisted)
        }
        uptime.value = 130
        guard case .responded = await bridge.claim(handle: handle) else {
            return XCTFail("A clock rollback renewed approval after the elapsed admission deadline")
        }
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
    }

    @MainActor
    func testReplayFromAnotherBridgeExpiresNativeClaimDuringCatalogRefresh() async throws {
        let testClock = try XCTUnwrap(clock)
        let observer = makeBridge(clock: { testClock.date })
        let account = authorityTestAccount()
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()),
                                          orderedAccounts: [account.specificAccount])
        for remaining in [0, 30] {
            let fixture = try makeFixture(id: 659 + remaining, name: "requestAccounts")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let receipt = try await recordNativeDelivery(handle: handle)
            XCTAssertEqual(receipt, .persisted)
            guard case .found(let pending) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(pending, approvedAt: testClock.date, accounts: [account])
            let processor = StorageExecutionProcessor(broadcasts: false)
            let release = TestGate<Void>()
            let cancelled = LockedTestValue(false)
            var refreshing = false
            let finalizer = NativeApprovalFinalizer(store: bridge, executionEnvironment: .init(
                requestProcessor: processor, broadcaster: StorageBroadcastSender(), clock: { testClock.date },
                waitForClaimObservation: { try await testClock.sleep(for: UInt64(($0 / .nanoseconds(1)).rounded(.up))) }
            ), refreshWalletCatalog: {
                refreshing = true
                defer { refreshing = false }
                await withTaskCancellationHandler {
                    await release.wait()
                } onCancel: { cancelled.value = true }
                return catalog
            }, makeSigningPreparation: { makeWalletSigningPreparationForTesting(scope: $0) },
            networkResolver: { _ in XCTFail("An expired native claim must not resolve the network"); return .unavailable },
            customDefinitionResult: { _ in .unavailable })
            var result: NativeApprovalOperation.Result?
            let task = Task { result = await finalizer.attempt(consent: consent) }
            defer { task.cancel(); release.resolve(()) }
            guard await expectEventually({ refreshing }) else { return }

            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
            let cutoff = testClock.date.addingTimeInterval(TimeInterval(remaining))
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": remaining * 1_000]
            raw["replayOnly"] = remaining == 0
            let replay = try authorityFixture(raw)
            let admission = await observer.enqueue(ingress: replay.ingress, profileIdentifier: nil)
            if remaining == 0 {
                guard case .unavailable = admission else { return XCTFail("Replay must wait for the native claim") }
            } else {
                let duplicate = try accepted(admission)
                XCTAssertEqual(duplicate.handle, handle)
                XCTAssertTrue(duplicate.approvalRequired)
            }
            guard await expectEventually({ !testClock.pendingSleeps.isEmpty }) else { return }
            testClock.advance(by: 1_000_000_000)
            if remaining > 0 {
                guard await expectEventually({ !testClock.pendingSleeps.isEmpty }) else { return }
                XCTAssertFalse(cancelled.value)
                XCTAssertNil(result)
                testClock.advance(to: cutoff)
            }
            guard await expectEventually({ cancelled.value && result != nil }) else { return }
            XCTAssertEqual(result, .interruptionRequired)
            XCTAssertTrue(refreshing)
            XCTAssertFalse(consent.authorizationIsAvailable)
            XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
            guard case .responded = await observer.claim(handle: handle) else {
                return XCTFail("The expired native claim must be terminal before the late refresh returns")
            }
            release.resolve(())
            guard await expectEventually({ !refreshing }) else { return }
            XCTAssertEqual(processor.calls, 0)
        }
    }

    @MainActor
    func testExecutorStagesShareTheOriginalElapsedClaimDeadline() async throws {
        let testClock = try XCTUnwrap(clock)
        bridge = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: .init(messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant })
        ))
        let fixture = try makeFixture(id: 649, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        testClock.advance(by: 60_000_000_000)
        testClock.setDate(testClock.date.addingTimeInterval(-40))
        let executor = DurableApprovalExecutor(store: bridge, environment: .init(
            requestProcessor: StorageExecutionProcessor(broadcasts: false), broadcaster: StorageBroadcastSender(),
            clock: { testClock.date }
        ))
        let outcome = await executor.execute(claim: claim, prepare: { context -> DurableApprovalExecutor.Preparation<Bool> in
            let first = await context.runBeforeDeadline {
                testClock.advance(by: 90_000_000_000)
                return true
            }
            guard case .stopped = first else { return .stopped(false) }
            let next = await context.runBeforeDeadline {
                XCTFail("An elapsed claim cannot start more work")
                return true
            }
            guard case .stopped = next else { return .stopped(false) }
            return .stopped(true)
        }, resolve: { _ in
            XCTFail("An elapsed claim cannot resolve consent")
            return .abandon
        })
        XCTAssertEqual(outcome, .preparationStopped(reason: true, release: .persisted))
        XCTAssertLessThan(testClock.date, claim.executionDeadline)
    }

    @MainActor
    func testPopupAndNativeGrantRetriesCannotRenewElapsedClaimLifetime() async throws {
        for native in [false, true] {
            let testClock = try XCTUnwrap(clock)
            let attempts = LockedTestValue(0)
            let releases = LockedTestValue(0)
            bridge = ExtensionBridge(store: ExtensionRequestFileStore(
                rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(
                    messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant },
                    accountAvailability: { _ in .init(validate: { true }, release: { releases.increment() }) },
                    networkAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                        if attempts.increment() == 1 { throw .busy }
                        testClock.advance(by: 110_000_000_000)
                        return .init(validate: { true })
                    }
                )
            ))
            let fixture = try makeFixture(id: native ? 646 : 645, name: "requestAccounts")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let account = authorityTestAccount()
            let consent = try Self.reviewedConsent(snapshot, approvedAt: testClock.date, accounts: [account])
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    throw Failure.expectedValue
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            let resolved = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision, accounts: [account.specificAccount])).get()
            guard claim.adoptForExecution(), case .authorized(let permit) = await bridge.authorize(claim: claim, approval: resolved),
                  permit.consumeExecution(), let completion = ApprovedCompletion.accountSelection(permit: permit) else {
                throw Failure.expectedValue
            }
            testClock.advance(by: 40_000_000_000)
            testClock.setDate(testClock.date.addingTimeInterval(-20))
            XCTAssertEqual(claim.deadline.remaining(at: testClock.date), .seconds(110))
            let result = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(result, .ownershipLost)
            XCTAssertEqual(attempts.value, 2)
            XCTAssertEqual(releases.value, 2)
            XCTAssertLessThan(testClock.date, claim.executionDeadline)
            XCTAssertLessThan(testClock.date, fixture.request.admissionDeadline)
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: fixture.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected current authority") }
            XCTAssertNil(authority.ethereumAccount)
        }
    }

    @MainActor
    func testElapsedClaimDeadlineBlocksOnlyUncommittedBroadcasts() async throws {
        for committed in [false, true] {
            let testClock = try XCTUnwrap(clock)
            bridge = ExtensionBridge(store: ExtensionRequestFileStore(
                rootURL: rootURL, directoryBoundary: rootURL,
                dependencies: .init(messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant })
            ))
            let fixture = try makeTransactionFixture(id: committed ? 648 : 647)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: committed ? "0x1" : "0x0")
            defer { execution.releaseLease() }
            if committed {
                let checkpoint = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(checkpoint, .persisted)
            }
            testClock.advanceUptime(by: 150_000_000_000)
            XCTAssertLessThan(testClock.date, claim.executionDeadline)
            if committed {
                XCTAssertTrue(execution.permit.canRetryCompletion)
                let broadcast = try XCTUnwrap(execution.broadcast)
                let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
                let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
                XCTAssertEqual(completed, .persisted)
            } else {
                XCTAssertFalse(execution.permit.isExecuting)
                XCTAssertFalse(execution.permit.canRetryCompletion)
                let checkpoint = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(checkpoint, .ownershipLost)
            }
        }
    }

    @MainActor
    func testElapsedAdmissionDeadlineStopsAClaimAfterWallClockRollback() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let testClock = try XCTUnwrap(clock)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 644, admissionDeadline: testClock.date.addingTimeInterval(30))
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        testClock.setDate(testClock.date.addingTimeInterval(-10))
        uptime.value = 130
        let result = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(result, .ownershipLost)
    }

    func testPopupClaimExpiresWhenProfileReadCrossesCorrectedDeadline() async throws {
        let fixture = try makeFixture(id: 642, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let testClock = try XCTUnwrap(clock)
        testClock.setDate(testClock.date.addingTimeInterval(-3_600))
        guard case .found(let corrected) = await bridge.load(handle: handle) else {
            return XCTFail("Expected corrected request")
        }
        let expiry = corrected.createdAt.addingTimeInterval(ExtensionBridge.requestTTL)
        testClock.setDate(expiry.addingTimeInterval(-0.01))
        let target = defaultProfileURL
        let reopened = makeBridge(clock: { testClock.date }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let result = readSnapshot(url, maximumBytes)
                if url == target { testClock.setDate(expiry) }
                return result
            }
        })
        guard case .responded = await reopened.claim(handle: handle) else {
            return XCTFail("A stale profile read must not produce an approval claim")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
    }

    func testBackwardClockCorrectionPreservesDeduplicationUntilAdmissionCutoff() async throws {
        let fixture = try makeFixture(id: 63)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let admissionCutoff = clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL +
                ExtensionBridge.admissionDeadlineFutureSkew
        )
        clock.setDate(clock.date.addingTimeInterval(
            -(ExtensionBridge.responseExpiry - 10 * 60)
        ))

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        _ = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        _ = try responseJSON(await observer.prepareResponseDelivery(
            id: handle.id,
            configurationKey: fixture.request.configurationKey,
            requestToken: handle.requestToken,
            profileIdentifier: nil, access: .worker
        ))
        let retry = try accepted(await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, handle)
        XCTAssertFalse(retry.approvalRequired)

        clock.setDate(admissionCutoff)
        guard case .expired = await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected retry expiry after deduplication cutoff") }
        guard case .missing = await observer.load(handle: handle) else {
            return XCTFail("Expected completed response retirement")
        }
    }

    func testLargeBackwardClockCorrectionFailsClosedAtCompletedByteCapacity() async throws {
        let completed = try await fillCompletedByteCapacity()
        let retained = try XCTUnwrap(completed.first)
        clock.setDate(clock.date.addingTimeInterval(-ExtensionBridge.responseExpiry * 2))
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 1000, host: "corrected.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected corrected-clock byte-capacity rejection") }
        let retry = try accepted(await observer.enqueue(
            ingress: retained.fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, retained.handle)
        XCTAssertFalse(retry.approvalRequired)
        guard case .found = await observer.load(handle: retained.handle) else {
            return XCTFail("Expected far-future completion retention")
        }
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, completed.count)
    }

    func testCompletedBeforeCreationFailsClosed() async throws {
        let fixture = try makeFixture(id: 64)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        try mutateFirstStoredRecord { record in
            let createdAt = try XCTUnwrap(record["createdAt"] as? Date)
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var completed = try XCTUnwrap(state["completed"] as? [String: Any])
            completed["since"] = createdAt.addingTimeInterval(-1)
            state["completed"] = completed
            record["state"] = state
        }

        guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected impossible chronology to fail closed")
        }
    }

    func testCorruptProfileFailsClosedWithoutBeingOverwritten() async throws {
        let fixture = try makeFixture(id: 70)
        _ = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: defaultProfileURL, options: .atomic)

        guard case .unavailable = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected corrupt profile to be unavailable")
        }
        guard case .unavailable = await bridge.enqueue(
            ingress: try makeFixture(id: 71).ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected fail-closed enqueue") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), corrupt)
    }

    func testUnsupportedSchemaFailsWithoutOverwriting()
        async throws {
        _ = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 730).ingress,
            profileIdentifier: nil
        ))
        var profile = try storedProfile()
        profile["schemaVersion"] = Int.max
        try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .binary,
            options: 0
        ).write(to: defaultProfileURL, options: .atomic)

        try await assertStoredProfileUnavailableAndUnchanged()
    }

    func testMalformedNativeClaimApprovalIsUnavailableWithoutOverwriting()
        async throws {
        let handle = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 731, name: "requestAccounts").ingress,
            profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        defer { claim.releaseUnapproved() }
        let original = try Data(contentsOf: defaultProfileURL)
        let invalidFields: [(String, Any?)] = [
            ("receipt", nil),
            ("approvedAt", nil),
            ("receipt", Data("invalid receipt".utf8)),
            ("approvedAt", clock.date.addingTimeInterval(-1)),
        ]
        for (field, value) in invalidFields {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateFirstStoredState("claimed") { claimed in
                var ownership = try XCTUnwrap(claimed["approval"] as? [String: Any])
                var native = try XCTUnwrap(ownership["native"] as? [String: Any])
                var approval = try XCTUnwrap(native["_0"] as? [String: Any])
                approval[field] = value
                native["_0"] = approval
                ownership["native"] = native
                claimed["approval"] = ownership
            }
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    @MainActor
    func testNativeClaimRequiresAValidExecutionContextAfterRestart()
        async throws {
        let execution = try await makeExecutableNativePermit(id: 732)
        defer { execution.permit.releaseLease() }

        let original = try Data(contentsOf: defaultProfileURL)
        let claimed = try firstStoredState("claimed")
        let ownership = try XCTUnwrap(claimed["approval"] as? [String: Any])
        let native = try XCTUnwrap(ownership["native"] as? [String: Any])
        let context = try XCTUnwrap(native["context"] as? [String: Any])
        var beforeApproval = context
        beforeApproval["observedAt"] = clock.date.addingTimeInterval(-1)
        var reversedDeadline = context
        reversedDeadline["executionDeadline"] = clock.date.addingTimeInterval(-1)
        var invalidRevisions = context
        invalidRevisions["revisions"] = ["ethereum": -1, "solana": 0]
        let invalidContexts: [[String: Any]?] = [
            nil, beforeApproval, reversedDeadline, invalidRevisions,
        ]
        for context in invalidContexts {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateFirstStoredState("claimed") { claimed in
                var ownership = try XCTUnwrap(claimed["approval"] as? [String: Any])
                var native = try XCTUnwrap(ownership["native"] as? [String: Any])
                native["context"] = context
                ownership["native"] = native
                claimed["approval"] = ownership
            }
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testCompletedStateRequiresBooleanAcknowledgementAfterRestart()
        async throws {
        let fixture = try makeFixture(id: 733)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        let invalidAcknowledgements: [Any?] = [nil, "false"]
        for value in invalidAcknowledgements {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateFirstStoredState("completed") { completed in
                completed["acknowledged"] = value
            }
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testNativeClaimPreservesApprovalTimeAcrossFailedWritesAndRejectsDuplicateExecution()
        async throws {
        let failWrites = LockedTestValue(false)
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                if failWrites.value, url.pathExtension == "state" {
                    throw Failure.injectedWrite
                }
                try baseIO.replace(data, url)
            }
            }
        )
        let fixture = try makeFixture(id: 719, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        ))
        let delivered = try await recordNativeDelivery(handle: admission.handle)
        XCTAssertEqual(delivered, .persisted)
        let approvedAt = clock.date
        failWrites.value = true
        let failed = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        )
        XCTAssertEqual(failed, .unavailable)
        clock.setDate(clock.date.addingTimeInterval(60))
        failWrites.value = false
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected the delayed native decision") }
        XCTAssertEqual(try nativeApproval(claim).approvedAt, approvedAt)
        XCTAssertEqual(try nativeApproval(claim).context.observedAt, clock.date)
        clock.setDate(clock.date.addingTimeInterval(10))
        for time in [approvedAt, clock.date] {
            let duplicate = await claimDeliveredNativeExecution(
                in: bridge, handle: admission.handle, approvedAt: time
            )
            XCTAssertEqual(duplicate, .executing)
        }
        let released = await bridge.abandon(claim: claim)
        XCTAssertEqual(released, .persisted)
    }

    func testNativeClaimIsProfileScopedAndReleaseIsTerminal() async throws {
        let profile = UUID()
        let fixture = try makeFixture(id: 720, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: profile).ingress,
            profileIdentifier: profile
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let approvedAt = clock.date
        clock.setDate(clock.date.addingTimeInterval(10))
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            return XCTFail("Expected delivered snapshot")
        }
        XCTAssertNil(snapshot.nativeApproval)
        XCTAssertNil(snapshot.nativeExecutionContext)
        XCTAssertFalse(snapshot.hasActiveExecution)
        guard case .executing = await bridge.claim(handle: handle) else {
            return XCTFail("Popup claim must not consume native delivery")
        }
        let wrongProfileHandle = RequestHandle(
            id: handle.id, token: handle.token, profileIdentifier: nil
        )
        guard case .missing = await claimDeliveredNativeExecution(
            in: bridge, handle: wrongProfileHandle, approvedAt: approvedAt
        ) else { return XCTFail("Expected profile isolation") }
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected native claim") }
        XCTAssertEqual(try nativeApproval(nativeClaim).approvedAt, approvedAt)
        let releasedClaim = await bridge.abandon(claim: nativeClaim)
        XCTAssertEqual(releasedClaim, .persisted)
        guard case .found(let released) = await bridge.load(handle: handle) else {
            return XCTFail("Expected released snapshot")
        }
        XCTAssertEqual(released.phase, .responded)
        XCTAssertNil(released.nativeApproval)
        let reclaimed = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: approvedAt)
        XCTAssertEqual(reclaimed, .responded)
    }

    @MainActor
    func testCanceledNativeStoreHopCannotCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 733)

        _ = execution.permit.recoveryResponse
        let checkpointTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await prepareReviewedBroadcast(execution.permit)
        }
        let checkpoint = await checkpointTask.value
        XCTAssertEqual(checkpoint, .ownershipLost)
        let rollback = await bridge.abandon(permit: execution.permit.permit)
        XCTAssertEqual(rollback, .persisted)
        let received = try responseJSON(await bridge.prepareResponseDelivery(
            id: execution.handle.id, configurationKey: execution.request.configurationKey,
            requestToken: execution.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((received["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    func testNativeExecutionRequiresExactReceiptAndValidApprovalTime() async throws {
        let fixture = try makeFixture(id: 734, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        _ = try await recordNativeDelivery(handle: admission.handle)
        guard case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected delivered request")
        }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let approvedAt = clock.date
        let original = try Data(contentsOf: defaultProfileURL)
        for mismatch in ["nonce", "runtime", "future", "past"] {
            let timestamp: Date
            switch mismatch {
            case "future": timestamp = approvedAt.addingTimeInterval(1)
            case "past": timestamp = snapshot.createdAt.addingTimeInterval(-1)
            default: timestamp = approvedAt
            }
            let consent = try await Self.reviewedConsent(
                snapshot, approvedAt: timestamp,
                nativeReceipt: .init(
                    nativeDeliveryNonce: mismatch == "nonce" ? .init(value: UUID()) : receipt.nativeDeliveryNonce,
                    owner: storedRequestNativeOwner(runtime: mismatch == "runtime" ? UUID() : receipt.owner.runtimeInstanceIdentifier)
                )
            )
            let claim = await bridge.claimNativeExecution(consent: consent)
            XCTAssertEqual(claim, .ownershipLost, mismatch)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original, mismatch)
        }
        guard case .claimed(let claimed) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected exact receipt to claim execution") }
        let fields = try firstStoredNativeApproval("claimed")
        XCTAssertEqual(Set(fields.keys), ["approvedAt", "receipt"])
        let abandoned = await bridge.abandon(claim: claimed)
        XCTAssertEqual(abandoned, .persisted)
        let lateConsent = try await Self.reviewedConsent(snapshot, approvedAt: approvedAt)
        let lateClaim = await bridge.claimNativeExecution(consent: lateConsent)
        XCTAssertEqual(lateClaim, .responded)
        let fresh = try accepted(await bridge.enqueue(ingress: makeFixture(id: 735).ingress, profileIdentifier: nil))
        XCTAssertNotEqual(fresh.handle.token, admission.handle.token)
        guard case .found(let freshSnapshot) = await bridge.load(handle: fresh.handle),
              case .queued(_, .unowned) = freshSnapshot.state else {
            return XCTFail("A new request must start without authorization")
        }
    }

    @MainActor
    func testOrphanedNativeExecutionIsInterruptedWithoutReplay() async throws {
        let execution = try await makeExecutableNativePermit(id: 721)

        execution.permit.releaseLease()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let result = try responseJSON(await observer.prepareResponseDelivery(
            id: execution.handle.id, configurationKey: execution.request.configurationKey,
            requestToken: execution.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((result["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
        let claimed = await claimDeliveredNativeExecution(in: observer, handle: execution.handle, approvedAt: clock.date)
        XCTAssertEqual(claimed, .responded)
        let lateCompletion = await completeReviewedExecution(execution.permit)
        XCTAssertEqual(lateCompletion, .persisted)
        let unchanged = try responseJSON(await observer.prepareResponseDelivery(
            id: execution.handle.id, configurationKey: execution.request.configurationKey,
            requestToken: execution.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((unchanged["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    @MainActor
    func testNativeInterruptionVerifiesReservedNonceBeforeCompletingLiveCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 77_465)
        defer { execution.permit.releaseLease() }
        guard case .found(let snapshot) = await bridge.load(handle: execution.handle) else {
            return XCTFail("Expected native execution")
        }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let profileURL = defaultProfileURL
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                if url == profileURL { throw Failure.injectedWrite }
            }
        })
        let prepared = await prepareReviewedBroadcast(execution.permit, in: writer)
        XCTAssertEqual(prepared, .retryablePersistenceFailure)
        XCTAssertNil(execution.permit.dispatch)

        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in url == indexURL ? .unavailable : read(url, limit) }
        })
        func interrupt(_ store: ExtensionBridge, runtime: UUID) async -> ExtensionBridge.NativeInterruptionResult {
            await store.interruptNativeApproval(handle: execution.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                                                runtimeInstanceIdentifier: runtime)
        }
        let wrongOwner = await interrupt(observer, runtime: UUID())
        XCTAssertEqual(wrongOwner, .ownershipLost)
        let deferred = await interrupt(observer, runtime: receipt.owner.runtimeInstanceIdentifier)
        XCTAssertEqual(deferred, .retryablePersistenceFailure)
        _ = try firstStoredState("broadcastPrepared")
        let interrupted = await interrupt(bridge, runtime: receipt.owner.runtimeInstanceIdentifier)
        XCTAssertEqual(interrupted, .responseReady)
        let delivered = try await deliveredAuthority(execution.handle)
        XCTAssertEqual(delivered.response as NSDictionary, notSubmittedResponse(for: execution.request).json(messages: .testingEnglish) as NSDictionary)
        let retried = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(retried, .ownershipLost)
        XCTAssertNil(execution.permit.dispatch)
    }

    @MainActor
    func testLateNativeBroadcastOutcomeSurvivesAnAlreadyDeliveredInterruption() async throws {
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, scenario) in [(false, false), (true, false), (false, true), (true, true)].enumerated() {
            let (rejected, journalUnavailable) = scenario
            let execution = try await makeExecutableNativePermit(id: 77_780 + index)
            guard case .found(let snapshot) = await bridge.load(handle: execution.handle) else { throw Failure.expectedValue }
            let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
            let owner = execution.permit
            let checkpointed = await prepareReviewedBroadcast(owner)
            XCTAssertEqual(checkpointed, .persisted)
            let checkpoint = try Data(contentsOf: defaultProfileURL)
            let sender = StorageBroadcastSender()
            if rejected { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "insufficient funds")))) }
            let broadcast = try XCTUnwrap(owner.broadcast)
            let dispatch = try XCTUnwrap(owner.dispatch)
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)

            let interruption = await bridge.interruptNativeApproval(handle: execution.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                                                                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier)
            XCTAssertEqual(interruption, .responseReady)
            let delivered = try await deliveredAuthority(execution.handle)
            XCTAssertEqual(delivered.response as NSDictionary, owner.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            let acknowledged = await bridge.acknowledgeResponse(handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker)
            XCTAssertEqual(acknowledged, .persisted)
            let writer = removalStore(configureIO: { io in
                let replace = io.replace
                io.replace = { data, url in
                    if journalUnavailable && url == journal { throw Failure.injectedWrite }
                    try replace(data, url)
                }
            })
            guard case .finished(.persisted) = writer.attemptCompletion(permit: owner.permit, result: result) else {
                return XCTFail("The broadcaster must preserve the RPC outcome after interruption")
            }

            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            await bridge.performMaintenance(profileIdentifier: nil)
            let repeated = try await deliveredAuthority(execution.handle)
            XCTAssertEqual(repeated.response as NSDictionary, delivered.response as NSDictionary)
            let rows = try nonceReservations(in: Data(contentsOf: journal))
            let row = try XCTUnwrap(rows.first { $0["requestID"] as? Int == execution.handle.id })
            XCTAssertEqual(row["phase"] as? String, rejected ? "rejected" : "accepted")
            try checkpoint.write(to: defaultProfileURL, options: .atomic)
            let recovered = try await deliveredAuthority(execution.handle)
            let final = try XCTUnwrap(result.response(for: owner.permit))
            XCTAssertEqual(recovered.response as NSDictionary, final.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    func testOrphanedNativeBroadcastPreservesRecoveryResponse() async throws {
        let execution = try await makeExecutableNativePermit(id: 722)

        let recovery = execution.permit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        execution.permit.releaseLease()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let delivered = try responseJSON(await observer.prepareResponseDelivery(
            id: execution.handle.id, configurationKey: execution.request.configurationKey,
            requestToken: execution.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        XCTAssertEqual(delivered as NSDictionary, recovery.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
    }

    func testClearingNativeDeliveryCannotTransferAnActiveClaim() async throws {
        let fixture = try makeFixture(id: 723, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        _ = try await recordNativeDelivery(handle: admission.handle)
        guard case .claimed(let claimed) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        ), case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected active native claim")
        }
        defer { claimed.releaseUnapproved() }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let cleared = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
            runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
        )
        XCTAssertEqual(cleared, .ownershipLost)
        let competing = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        )
        XCTAssertEqual(competing, .executing)
        let interrupted = await bridge.interruptNativeApproval(
            handle: admission.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
            runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
        )
        XCTAssertEqual(interrupted, .interrupted)
        let received = try responseJSON(await bridge.prepareResponseDelivery(
            id: admission.handle.id, configurationKey: fixture.request.configurationKey,
            requestToken: admission.handle.requestToken, profileIdentifier: nil, access: .worker
        ))
        XCTAssertEqual((received["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    #if os(macOS)

    func testNativeAgentRouteRoundTripsOnlyTheOpaqueHandle() throws {
        let handle = RequestHandle(
            id: 722,
            token: .init(value: UUID()),
            profileIdentifier: UUID()
        )
        let nativeDeliveryNonce = NativeDeliveryNonce(
            value: UUID()
        )
        let approval = NativeAgentRoute.approval(
            workflowVersion: ExtensionBridge.workflowVersion,
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce
        )
        XCTAssertEqual(NativeAgentRoute(url: approval.url), approval)
        XCTAssertTrue(approval.url.absoluteString.contains(
            "nativeDeliveryNonce=\(nativeDeliveryNonce.rawValue)"
        ))
        XCTAssertFalse(approval.url.absoluteString.contains("signPersonalMessage"))
        XCTAssertEqual(
            NativeAgentRoute(url: NativeAgentRoute.showWallet(
                workflowVersion: ExtensionBridge.workflowVersion
            ).url),
            .showWallet(workflowVersion: ExtensionBridge.workflowVersion)
        )
        var components = try XCTUnwrap(URLComponents(
            url: approval.url,
            resolvingAgainstBaseURL: false
        ))
        components.queryItems?.removeAll(where: {
            $0.name == "nativeDeliveryNonce"
        })
        XCTAssertNil(components.url.flatMap { NativeAgentRoute(url: $0) })
        components = try XCTUnwrap(URLComponents(
            url: approval.url,
            resolvingAgainstBaseURL: false
        ))
        components.queryItems?.append(URLQueryItem(name: "body", value: "forged"))
        XCTAssertNil(components.url.flatMap { NativeAgentRoute(url: $0) })
    }
    #endif

    func testNativeTransactionDecisionRebuildsOnlyMutableExecutionFields() async throws {
        let original = Transaction(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x1",
            gas: "0xc350",
            value: "0x3",
            data: "0x1234",
            preparedFee: .legacy(gasPrice: 10),
            feeSource: .manual
        )
        var edited = original
        edited.nonce = "0x" + String(repeating: "0", count: 64) + "2"
        edited.gas = "0x" + String(repeating: "0", count: 64) + "6000"
        edited.replacePreparedFee(
            .legacy(gasPrice: 20),
            provenance: .init(gasPrice: .slider)
        )
        let resolvedNetwork = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(
                    URL(string: "https://rpc.example")!
                ),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let account = WalletAccount(
            address: original.from,
            coin: .ethereum,
            derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0",
            publicKey: "",
            extendedPublicKey: ""
        )
        let action = SendTransactionAction(
            transaction: original,
            resolvedNetwork: resolvedNetwork,
            walletId: "wallet",
            account: account
        )
        let execution = try XCTUnwrap(
            DappApprovalDecision.TransactionExecution(
                edited,
                reviewedNetwork: resolvedNetwork,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            )
        )
        let rebuilt = try XCTUnwrap(execution.applying(to: action))
        XCTAssertEqual(rebuilt.from, original.from)
        XCTAssertEqual(rebuilt.to, original.to)
        XCTAssertEqual(rebuilt.value, original.value)
        XCTAssertEqual(rebuilt.data, original.data)
        XCTAssertEqual(rebuilt.accessList, original.accessList)
        XCTAssertEqual(rebuilt.nonce, "0x2")
        XCTAssertEqual(rebuilt.gas, "0x6000")
        XCTAssertEqual(rebuilt.preparedFee, edited.preparedFee)
        XCTAssertEqual(rebuilt.feeProvenance, edited.feeProvenance)

        let changedEndpoint = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(
                    URL(string: "https://other-rpc.example")!
                ),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let changedAction = SendTransactionAction(
            transaction: original,
            resolvedNetwork: changedEndpoint,
            walletId: "wallet",
            account: account
        )
        XCTAssertNil(execution.applying(to: changedAction))

    }

    func testTransactionDecisionPreservesFeeProvenance() throws {
        let network = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let legacy = PreparedTransactionFee.legacy(gasPrice: 10)
        let eip1559 = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 10
        )
        let sources: [TransactionFeeSource] = [.automatic, .dapp, .slider, .manual]
        var cases: [(PreparedTransactionFee, TransactionFeeProvenance)] = [
            (legacy, .init()),
            (eip1559, .init()),
            (eip1559, .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .manual)),
        ]
        for source in sources {
            cases.append((legacy, .init(gasPrice: source)))
            cases.append((eip1559, .init(maxPriorityFeePerGas: source, maxFeePerGas: source)))
        }

        for (fee, provenance) in cases {
            let transaction = Transaction(
                from: "0x0000000000000000000000000000000000000001",
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x1",
                gas: "0x5208",
                value: "0x0",
                data: "0x",
                preparedFee: fee,
                feeProvenance: provenance
            )
            let action = SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: network,
                walletId: "wallet",
                account: WalletAccount(
                    address: transaction.from,
                    coin: .ethereum,
                    derivation: .default,
                    derivationPath: "m/44'/60'/0'/0/0",
                    publicKey: "",
                    extendedPublicKey: ""
                )
            )
            let execution = try XCTUnwrap(DappApprovalDecision.TransactionExecution(
                transaction,
                reviewedNetwork: network,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            ))
            let rebuilt = try XCTUnwrap(execution.applying(to: action))
            XCTAssertEqual(rebuilt.preparedFee, fee)
            XCTAssertEqual(rebuilt.feeProvenance, provenance)
        }
    }

    #if os(macOS)
    func testExpectedRuntimeRefreshesAfterBundleReplacement() throws {
        let bundleURL = try makeAmbientBundle(name: "Installed", build: "148")
        let previous = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))
        XCTAssertTrue(previous.installedVersionMatches)

        let replacementURL = try makeAmbientBundle(name: "Replacement", build: "149")
        try FileManager.default.removeItem(at: bundleURL)
        try FileManager.default.moveItem(at: replacementURL, to: bundleURL)

        XCTAssertFalse(previous.installedVersionMatches)
        let current = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))
        XCTAssertEqual(current.version, .init(marketing: "1.0.99", build: "149"))
        XCTAssertTrue(current.installedVersionMatches)
    }

    @MainActor
    func testCurrentRuntimeIdentityRoundTripsItsWorkflowAndInstalledVersion() throws {
        let bundleURL = try makeAmbientBundle(name: "Current", build: "148")
        let identity = try XCTUnwrap(AmbientRuntimeIdentity.current(
            bundle: try XCTUnwrap(Bundle(url: bundleURL)),
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            launchedAt: Date(timeIntervalSince1970: 9_001)
        ))
        XCTAssertEqual(identity.workflowVersion, ExtensionBridge.workflowVersion)
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier, directoryURL: directoryURL
        ), identity)
        XCTAssertTrue(identity.isCompatible(
            withWorkflowVersion: ExtensionBridge.workflowVersion, expectedVersion: identity.version
        ))
    }

    func testRuntimeIdentityRejectsMalformedWorkflowVersions() throws {
        let bundleURL = try makeAmbientBundle(name: "Invalid", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 792, bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_001)
        )
        let original = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(identity)
        ) as? [String: Any])
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let invalidValues: [Any?] = [nil, 0, -1, "4", NSNull(), true, 1.5]
        for value in invalidValues {
            var json = original
            json["workflowVersion"] = value
            try JSONSerialization.data(withJSONObject: json).write(
                to: directoryURL.appendingPathComponent("792.json"), options: .atomic
            )
            XCTAssertNil(AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier, directoryURL: directoryURL
            ))
        }
    }

    func testRuntimeIdentityLoadsMismatchedWorkflowForRejection() throws {
        let bundleURL = try makeAmbientBundle(name: "Protocol", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 791,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 1_789_118_464.514548),
            workflowVersion:
                ExtensionBridge.workflowVersion + 1
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(identity).write(
            to: directoryURL.appendingPathComponent("791.json"),
            options: .atomic
        )
        XCTAssertEqual(
            AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier,
                directoryURL: directoryURL
            ),
            identity
        )
        XCTAssertFalse(identity.isCompatible(
            withWorkflowVersion: ExtensionBridge.workflowVersion, expectedVersion: identity.version
        ))
    }

    @MainActor
    func testRuntimeIdentityPersistenceReportsWriteFailure() throws {
        let bundleURL = try makeAmbientBundle(name: "Persist", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_001)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")

        try Data("occupied".utf8).write(to: directoryURL)
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
        try FileManager.default.removeItem(at: directoryURL)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o500]
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directoryURL.path
            )
        }
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ), identity)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directoryURL.path),
            ["\(identity.processIdentifier).json"]
        )
    }

    @MainActor
    func testRuntimeIdentityClearReportsRemovalFailureAndRetries() throws {
        let bundleURL = try makeAmbientBundle(name: "Clear", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_002)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.persistForCurrentProcess(directoryURL: directoryURL))

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: directoryURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directoryURL.path
            )
        }
        XCTAssertFalse(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ), identity)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directoryURL.path
        )
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
    }

    @MainActor
    func testRuntimeIdentityClearPreservesReplacementInstance() throws {
        let bundleURL = try makeAmbientBundle(name: "Replaced", build: "148")
        let original = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_003)
        )
        let replacement = try runtimeIdentity(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(original.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: original.processIdentifier,
            directoryURL: directoryURL
        ), original)
        XCTAssertTrue(replacement.persistForCurrentProcess(directoryURL: directoryURL))

        XCTAssertFalse(original.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: original.processIdentifier,
            directoryURL: directoryURL
        ), replacement)
        XCTAssertTrue(replacement.clearForCurrentProcess(directoryURL: directoryURL))
    }

    @MainActor
    func testRuntimeIdentityMutationsRejectAnotherProcess() throws {
        let bundleURL = try makeAmbientBundle(name: "Foreign", build: "148")
        let processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier == 1 ? 2 : 1
        let identity = try runtimeIdentity(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertFalse(identity.persistForCurrentProcess(directoryURL: directoryURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryURL.path))
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(identity).write(
            to: directoryURL.appendingPathComponent("\(processIdentifier).json"),
            options: .atomic
        )
        XCTAssertFalse(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertEqual(AmbientRuntimeIdentity.load(
            processIdentifier: processIdentifier,
            directoryURL: directoryURL
        ), identity)
    }

    @MainActor
    func testRuntimeIdentityClearDoesNotCreateMissingDirectory() throws {
        let bundleURL = try makeAmbientBundle(name: "Missing", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_004)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertTrue(identity.clearForCurrentProcess(directoryURL: directoryURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directoryURL.path))
    }

    func testRuntimeIdentityRejectsMalformedAndMismatchedFiles() throws {
        let bundleURL = try makeAmbientBundle(name: "Invalid", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 795,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_005)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let fileURL = directoryURL.appendingPathComponent("795.json")
        let data = try JSONEncoder().encode(identity)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object["processIdentifier"] = 796
        let wrongPID = try JSONSerialization.data(withJSONObject: object)
        object["processIdentifier"] = 795
        object["bundlePath"] = "/not-an-app"
        let invalidIdentity = try JSONSerialization.data(withJSONObject: object)

        for invalid in [
            Data(), Data("{".utf8), Data(repeating: 0x20, count: 4_097),
            wrongPID, invalidIdentity,
        ] {
            try invalid.write(to: fileURL, options: .atomic)
            XCTAssertNil(AmbientRuntimeIdentity.load(
                processIdentifier: identity.processIdentifier,
                directoryURL: directoryURL
            ))
        }
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: 0,
            directoryURL: directoryURL
        ))
    }

    func testRuntimeIdentityRejectsUnreadableOrUnsafeFiles() throws {
        let bundleURL = try makeAmbientBundle(name: "Unreadable", build: "148")
        let identity = try runtimeIdentity(
            processIdentifier: 796,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 9_006)
        )
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let fileURL = directoryURL.appendingPathComponent("796.json")
        try JSONEncoder().encode(identity).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0],
            ofItemAtPath: fileURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        }
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createSymbolicLink(
            at: fileURL,
            withDestinationURL: directoryURL.appendingPathComponent("missing")
        )
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: identity.processIdentifier,
            directoryURL: directoryURL
        ))
    }

    func testRuntimeIdentityReturnsNilForMissingFile() throws {
        let directoryURL = rootURL.appendingPathComponent("runtime-identities")
        XCTAssertNil(AmbientRuntimeIdentity.load(
            processIdentifier: 797,
            directoryURL: directoryURL
        ))
    }

    @MainActor
    func testNativeAgentResolutionDoesNotVerifyBeforeAProcessAction() async throws {
        let currentURL = try makeAmbientBundle(name: "Unlaunched", build: "149")
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("Selecting a candidate must leave verification to launch")
                    return false
                },
                helpers: { [] },
                identity: { _ in nil }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
    }

    @MainActor
    func testNativeAgentUnknownRuntimePollsVerifyOnlyBeforeQuit() async throws {
        let currentURL = try makeAmbientBundle(name: "Starting", build: "149")
        let uptime = LockedTestValue<UInt64>(0)
        let isRunning = LockedTestValue(true)
        let verifications = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTAssertGreaterThanOrEqual(uptime.value, 1_000_000_000)
                    verifications.withValue { $0 += 1 }
                    return true
                },
                helpers: {
                    isRunning.value
                        ? [
                            self.runtimeHelper(
                                processIdentifier: 798,
                                bundleURL: currentURL,
                                launchDate: Date(timeIntervalSince1970: 9_000),
                                isRunning: { isRunning.value },
                                requestQuit: {
                                    XCTAssertEqual(verifications.value, 1)
                                    quitCount.withValue { $0 += 1 }
                                    isRunning.value = false
                                    return true
                                }
                            )
                        ] : []
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
        XCTAssertEqual(verifications.value, 1)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionRevalidatesRetirementAfterSuspension() async throws {
        let currentURL = try makeAmbientBundle(name: "Retirement Passes", build: "149")
        let launchDate = Date(timeIntervalSince1970: 9_500)
        let processIdentifiers: [Int32] = [861, 862, 863, 864]
        let identities = try Dictionary(
            uniqueKeysWithValues: processIdentifiers.map {
                (
                    $0,
                    try runtimeIdentity(
                        processIdentifier: $0,
                        bundleURL: currentURL,
                        launchDate: launchDate,
                        workflowVersion: ExtensionBridge.workflowVersion + 1
                    )
                )
            })
        let pass = LockedTestValue(0)
        let verifiedPasses = LockedTestValue([Int]())
        var retiredProcesses = [Int32]()
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { url in
                    XCTAssertEqual(url, currentURL)
                    verifiedPasses.withValue { $0.append(pass.value) }
                    return true
                },
                helpers: {
                    guard pass.value < 2 else { return [] }
                    return processIdentifiers[(pass.value * 2)..<(pass.value * 2 + 2)].map { processIdentifier in
                        self.runtimeHelper(
                            processIdentifier: processIdentifier,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                XCTAssertEqual(verifiedPasses.value, Array(0...pass.value))
                                retiredProcesses.append(processIdentifier)
                                return true
                            }
                        )
                    }
                },
                identity: { identities[$0] },
                sleepUntil: { _ in pass.withValue { $0 += 1 } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertEqual(
            selected,
            .launch(url: currentURL))
        XCTAssertEqual(verifiedPasses.value, [0, 1])
        XCTAssertEqual(retiredProcesses, processIdentifiers)
    }

    @MainActor
    func testNativeAgentResolutionIgnoresOtherPaths() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "148")
        let otherURL = try makeAmbientBundle(name: "Other", build: "149")
        let launchDate = Date(timeIntervalSince1970: 10_000)
        let identities = [
            Int32(801): try runtimeIdentity(
                processIdentifier: 801,
                bundleURL: currentURL,
                launchDate: launchDate
            ),
            Int32(802): try runtimeIdentity(
                processIdentifier: 802,
                bundleURL: otherURL,
                launchDate: launchDate
            ),
        ]
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == currentURL },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 801,
                            bundleURL: currentURL,
                            launchDate: launchDate
                        ),
                        self.runtimeHelper(
                            processIdentifier: 802,
                            bundleURL: otherURL,
                            launchDate: launchDate
                        ),
                    ]
                },
                identity: { identities[$0] }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let runtimeInstanceIdentifier
            ) = selected
        else { return XCTFail("Expected running target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, 801)
        XCTAssertEqual(
            runtimeInstanceIdentifier,
            identities[801]?.instanceIdentifier
        )
    }

    @MainActor
    func testNativeAgentResolutionFailsClosedWhenUnknownRetirementIsRefused()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Unknown", build: "148")
        let uptime = LockedTestValue<UInt64>(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 811,
                            bundleURL: currentURL,
                            launchDate: Date(timeIntervalSince1970: 11_000),
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return false
                            }
                        )
                    ]
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertNil(selected)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionLaunchesAfterLegacyRuntimeExits() async throws {
        let currentURL = try makeAmbientBundle(name: "Legacy", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_500)
        let uptime = LockedTestValue<UInt64>(0)
        let isLegacyRunning = LockedTestValue(true)
        let requestCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isLegacyRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 812,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isLegacyRunning.value },
                            requestQuit: {
                                requestCount.withValue { $0 += 1 }
                                isLegacyRunning.value = false
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(requestCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionAllowsNewRuntimeToPublishIdentity() async throws {
        let currentURL = try makeAmbientBundle(name: "Starting", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_600)
        let identity = try runtimeIdentity(
            processIdentifier: 813,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let uptime = LockedTestValue<UInt64>(0)
        var publishedIdentity: AmbientRuntimeIdentity?
        let isRunning = LockedTestValue(true)
        let identityReadCount = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 813,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                isRunning.value = false
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in
                    identityReadCount.withValue { $0 += 1 }
                    if uptime.value >= 350_000_000 {
                        publishedIdentity = identity
                    }
                    return publishedIdentity
                },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let instanceIdentifier
            ) = selected
        else { return XCTFail("Expected running helper target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, identity.processIdentifier)
        XCTAssertEqual(instanceIdentifier, identity.instanceIdentifier)
        XCTAssertGreaterThan(identityReadCount.value, 5)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionRechecksIdentityBeforeUnknownRetirement()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Boundary", build: "149")
        let launchDate = Date(timeIntervalSince1970: 11_650)
        let identity = try runtimeIdentity(
            processIdentifier: 817,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let uptime = LockedTestValue<UInt64>(0)
        let boundaryReadCount = LockedTestValue(0)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 817,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in
                    guard uptime.value >= 1_000_000_000 else { return nil }
                    boundaryReadCount.withValue { $0 += 1 }
                    return boundaryReadCount.value > 1 ? identity : nil
                },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                _,
                let processIdentifier,
                let instanceIdentifier
            ) = selected
        else { return XCTFail("Expected running helper target") }
        XCTAssertEqual(processIdentifier, identity.processIdentifier)
        XCTAssertEqual(instanceIdentifier, identity.instanceIdentifier)
        XCTAssertEqual(boundaryReadCount.value, 2)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionPreservesUnknownOtherPath() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 814,
                            bundleURL: otherURL,
                            launchDate: Date(timeIntervalSince1970: 11_700),
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in nil }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 0)
    }

    @MainActor
    func testUnknownSamePathRetirementPreservesUnknownOtherPath()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let launchDate = Date(timeIntervalSince1970: 11_800)
        let uptime = LockedTestValue<UInt64>(0)
        let samePathIsRunning = LockedTestValue(true)
        let samePathQuitCount = LockedTestValue(0)
        let otherPathQuitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    var result = [
                        self.runtimeHelper(
                            processIdentifier: 815,
                            bundleURL: otherURL,
                            launchDate: launchDate,
                            requestQuit: {
                                otherPathQuitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                    if samePathIsRunning.value {
                        result.append(
                            self.runtimeHelper(
                                processIdentifier: 816,
                                bundleURL: currentURL,
                                launchDate: launchDate,
                                isRunning: { samePathIsRunning.value },
                                requestQuit: {
                                    samePathQuitCount.withValue { $0 += 1 }
                                    samePathIsRunning.value = false
                                    return true
                                }
                            ))
                    }
                    return result
                },
                identity: { _ in nil },
                uptime: { uptime.value },
                sleepUntil: { deadline in uptime.withValue { $0 = max($0, deadline) } }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(samePathQuitCount.value, 1)
        XCTAssertEqual(otherPathQuitCount.value, 0)
    }

    @MainActor
    func testNativeAgentResolutionRetiresIncompatibleRuntimeBeforeLaunch() async throws {
        let currentURL = try makeAmbientBundle(name: "Incompatible", build: "148")
        let launchDate = Date(timeIntervalSince1970: 12_000)
        let identity = try runtimeIdentity(
            processIdentifier: 821,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let isRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 821,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isRunning.value },
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in identity },
                sleepUntil: { _ in isRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected launch target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionTargetsCompatibleSamePathRuntime() async throws {
        let currentURL = try makeAmbientBundle(name: "Mixed", build: "148")
        let launchDate = Date(timeIntervalSince1970: 13_000)
        let compatible = try runtimeIdentity(
            processIdentifier: 831,
            bundleURL: currentURL,
            launchDate: launchDate
        )
        let incompatible = try runtimeIdentity(
            processIdentifier: 832,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let incompatibleIsRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)
        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    var result = [
                        self.runtimeHelper(
                            processIdentifier: 831,
                            bundleURL: currentURL,
                            launchDate: launchDate
                        )
                    ]
                    if incompatibleIsRunning.value {
                        result.append(
                            self.runtimeHelper(
                                processIdentifier: 832,
                                bundleURL: currentURL,
                                launchDate: launchDate,
                                isRunning: { incompatibleIsRunning.value },
                                requestQuit: {
                                    quitCount.withValue { $0 += 1 }
                                    return true
                                }
                            ))
                    }
                    return result
                },
                identity: { processIdentifier in
                    processIdentifier == 831 ? compatible : incompatible
                },
                sleepUntil: { _ in incompatibleIsRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .running(
                let selectedURL,
                let processIdentifier,
                let runtimeInstanceIdentifier
            ) = selected
        else { return XCTFail("Expected running target") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(processIdentifier, 831)
        XCTAssertEqual(
            runtimeInstanceIdentifier,
            compatible.instanceIdentifier
        )
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionRejectsOldBuildAtCurrentPath() async throws {
        let currentURL = try makeAmbientBundle(name: "Current", build: "149")
        let oldURL = try makeAmbientBundle(name: "Old", build: "148")
        let launchDate = Date(timeIntervalSince1970: 13_500)
        let identity = AmbientRuntimeIdentity(
            instanceIdentifier: UUID(),
            processIdentifier: 833,
            bundlePath: currentURL.standardizedFileURL.path,
            version: try XCTUnwrap(
                AmbientRuntimeIdentity.bundleVersion(at: oldURL)
            ),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: launchDate
        )
        let isRunning = LockedTestValue(true)
        let quitCount = LockedTestValue(0)

        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    guard isRunning.value else { return [] }
                    return [
                        self.runtimeHelper(
                            processIdentifier: 833,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            isRunning: { isRunning.value },
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return true
                            }
                        )
                    ]
                },
                identity: { _ in identity },
                sleepUntil: { _ in isRunning.value = false }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        guard let selected,
            case .launch(let selectedURL) = selected
        else { return XCTFail("Expected a fresh helper launch") }
        XCTAssertEqual(selectedURL, currentURL)
        XCTAssertEqual(quitCount.value, 1)
    }

    @MainActor
    func testNativeAgentResolutionFailsClosedWhenRetirementIsRefused()
        async throws
    {
        let currentURL = try makeAmbientBundle(name: "Refuses Quit", build: "149")
        let launchDate = Date(timeIntervalSince1970: 13_550)
        let identity = try runtimeIdentity(
            processIdentifier: 835,
            bundleURL: currentURL,
            launchDate: launchDate,
            workflowVersion: ExtensionBridge.workflowVersion + 1
        )
        let quitCount = LockedTestValue(0)

        let selected = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in true },
                helpers: {
                    [
                        self.runtimeHelper(
                            processIdentifier: 835,
                            bundleURL: currentURL,
                            launchDate: launchDate,
                            requestQuit: {
                                quitCount.withValue { $0 += 1 }
                                return false
                            }
                        )
                    ]
                },
                identity: { _ in identity }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: currentURL)),
            deadline: UInt64.max
        )

        XCTAssertNil(selected)
        XCTAssertEqual(quitCount.value, 1)
    }

    func testNativeAgentCompatibilityRejectsReceiptOwnerAtOtherPath()
        throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 834,
            bundleURL: otherURL,
            launchDate: Date(timeIntervalSince1970: 13_600)
        )

        XCTAssertFalse(try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: expectedURL)).isCompatible(
            identity, runtimeURL: otherURL
        ))
        XCTAssertTrue(try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: otherURL)).isCompatible(
            identity, runtimeURL: otherURL
        ))
    }

    @MainActor
    func testReceiptObservationUsesExactProcessIdentity() async throws {
        let url = try makeAmbientBundle(name: "Receipt Identity", build: "149")
        let original = try runtimeIdentity(
            processIdentifier: 844, bundleURL: url,
            launchDate: Date(timeIntervalSince1970: 14_000)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try XCTUnwrap(original.nativeDeliveryOwner)
        )
        for scenario in ["missing", "terminated", "reused", "unreadableStart", "unreadableIdentity", "differentIdentity"] {
            var lookups = [Int32]()
            let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in XCTFail("Unconfirmed owners must not verify signatures"); return false },
                helper: { pid in
                    lookups.append(pid)
                    guard scenario != "missing" else { return nil }
                    return NativeAgentLauncher.RuntimeHelper(
                        processIdentifier: pid,
                        bundleURL: url,
                        processStartDate: scenario == "unreadableStart" ? nil : original.launchedAt.addingTimeInterval(scenario == "reused" ? 1 : 0),
                        isRunning: { scenario != "terminated" },
                        requestQuit: { XCTFail("Unverified owners must not be quit"); return false }
                    )
                },
                identity: { _ in
                    if scenario == "unreadableIdentity" { return nil }
                    return AmbientRuntimeIdentity(
                        instanceIdentifier: scenario == "differentIdentity" ? UUID() : original.instanceIdentifier,
                        processIdentifier: original.processIdentifier,
                        bundlePath: original.bundlePath,
                        version: original.version,
                        workflowVersion: original.workflowVersion,
                        launchedAt: original.launchedAt
                    )
                }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: url, version: original.version)
            )
            XCTAssertEqual(lookups, [original.processIdentifier])
            if ["missing", "terminated", "reused"].contains(scenario) {
                guard case .absent = status else { XCTFail("Expected absent: \(scenario)"); continue }
            } else {
                guard case .unidentified = status else { XCTFail("Expected indeterminate: \(scenario)"); continue }
            }
        }
    }

    @MainActor
    func testCompatibleRuntimeObservationsNeverVerifyCode() throws {
        let bundleURL = try makeAmbientBundle(name: "Observed Runtime", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: identity.launchedAt
        )
        let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
            helperURL: { bundleURL },
            validate: { _ in
                XCTFail("Observation must not verify code")
                return false
            },
            helpers: { [helper] },
            helper: { _ in helper },
            identity: { _ in identity }
        ))
        let owner = try XCTUnwrap(identity.nativeDeliveryOwner)
        let expected = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))

        for _ in 0..<3 {
            guard case .compatible(let observed) = launcher.observe(owner: owner) else {
                return XCTFail("Expected compatible receipt owner")
            }
            XCTAssertEqual(observed.identity, identity)
            XCTAssertTrue(launcher.isConfirmed(expected, deadline: UInt64.max))
        }
    }

    @MainActor
    func testRuntimeObservationRechecksIdentityBeforeReportingCompatibility() throws {
        let bundleURL = try makeAmbientBundle(name: "Changing Observed Runtime", build: "149")
        let original = try runtimeIdentity(
            processIdentifier: 849,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let replacement = try runtimeIdentity(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: original.launchedAt
        )
        let helper = runtimeHelper(
            processIdentifier: original.processIdentifier,
            bundleURL: bundleURL,
            launchDate: original.launchedAt
        )
        let owner = try XCTUnwrap(original.nativeDeliveryOwner)
        let expected = try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL))

        for confirm in [false, true] {
            let identityReads = LockedTestValue(0)
            let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("Observation must not verify code")
                    return false
                },
                helpers: { [helper] },
                helper: { _ in helper },
                identity: { _ in
                    identityReads.withValue { $0 += 1 }
                    return identityReads.value == 1 ? original : replacement
                }
            ))

            if confirm {
                XCTAssertFalse(launcher.isConfirmed(expected, deadline: UInt64.max))
            } else {
                guard case .unidentified = launcher.observe(owner: owner, expected: expected) else {
                    return XCTFail("A changed runtime must not retain ownership")
                }
            }
            XCTAssertEqual(identityReads.value, 2)
        }
    }

    @MainActor
    func testRuntimeConfirmationStopsAtDeadlineDuringObservation() throws {
        let bundleURL = try makeAmbientBundle(name: "Confirmation Deadline", build: "149")
        let identity = try runtimeIdentity(
            processIdentifier: 850,
            bundleURL: bundleURL,
            launchDate: Date(timeIntervalSince1970: 14_100)
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: identity.launchedAt
        )
        let uptime = LockedTestValue<UInt64>(0)
        let launcher = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: { _ in
                XCTFail("Observation must not verify code")
                return false
            },
            helpers: { [helper] },
            identity: { _ in
                uptime.value = 50_000_000
                return identity
            },
            uptime: { uptime.value }
        ))

        XCTAssertFalse(launcher.isConfirmed(
            try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: bundleURL)),
            deadline: 50_000_000
        ))
    }

    @MainActor
    func testRuntimeRetirementVerificationRechecksIdentityAfterCodeVerification() async throws {
        let bundleURL = try makeAmbientBundle(name: "Replaced During Verification", build: "149")
        let launchDate = Date(timeIntervalSince1970: 14_100)
        let original = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let replacement = try runtimeIdentity(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let helper = runtimeHelper(
            processIdentifier: 845,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        var identity = original
        let verifications = LockedTestValue(0)
        let entered = expectation(description: "runtime verification suspended")
        let release = TestGate<Void>()
        defer { release.resolve(()) }
        let verification = Task {
            await NativeAgentLauncher(dependencies: launcherTestDependencies(
                helperURL: { bundleURL },
                validate: { _ in
                    verifications.withValue { $0 += 1 }
                    entered.fulfill()
                    await release.wait()
                    return true
                },
                identity: { _ in identity }
            )).verifiedExpectedRuntime(for: .init(helper: helper, identity: original))
        }
        await fulfillment(of: [entered], timeout: 2)
        identity = replacement
        release.resolve(())
        let verified = await verification.value

        XCTAssertNil(verified)
        XCTAssertEqual(verifications.value, 1)
    }

    @MainActor
    func testRuntimeObservationRejectsAnInstalledVersionDifferentFromCapturedVersion() throws {
        let bundleURL = try makeAmbientBundle(name: "Updated Since Capture", build: "149")
        let launchDate = Date(timeIntervalSince1970: 14_150)
        let identity = AmbientRuntimeIdentity(
            instanceIdentifier: UUID(),
            processIdentifier: 848,
            bundlePath: bundleURL.path,
            version: .init(marketing: "1.0.99", build: "148"),
            workflowVersion: ExtensionBridge.workflowVersion,
            launchedAt: launchDate
        )
        let helper = runtimeHelper(
            processIdentifier: identity.processIdentifier,
            bundleURL: bundleURL,
            launchDate: launchDate
        )
        let verifications = LockedTestValue(0)
        let validate: @MainActor @Sendable (URL) async -> Bool = { url in
            XCTAssertEqual(url, bundleURL)
            verifications.withValue { $0 += 1 }
            return true
        }
        let confirmed = NativeAgentLauncher(dependencies: launcherTestDependencies(
            validate: validate,
            helpers: { [helper] },
            identity: { _ in identity }
        )).isConfirmed(
            .init(url: bundleURL, version: identity.version),
            deadline: UInt64.max
        )
        XCTAssertFalse(confirmed)
        XCTAssertEqual(verifications.value, 0)

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: validate,
                helper: { pid in
                ([helper]).first { $0.processIdentifier == pid }
            },
                identity: { _ in identity }
            )).observe(
                owner: try XCTUnwrap(identity.nativeDeliveryOwner),
                expected: .init(url: bundleURL, version: identity.version)
            )
        guard case .unidentified = status else {
            return XCTFail("An updated installed bundle must invalidate captured compatibility")
        }
        XCTAssertEqual(verifications.value, 0)
    }

    @MainActor
    func testReceiptOwnerMetadataIgnoresUnidentifiedOtherPath() async throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let otherURL = try makeAmbientBundle(name: "Other Legacy", build: "148")
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: expectedURL)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try nativeDeliveryOwner(runtime: UUID(), bundleURL: expectedURL)
        )

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == expectedURL },
                helper: { pid in
                ([self.runtimeHelper(
                    processIdentifier: 836,
                    bundleURL: otherURL,
                    launchDate: Date(timeIntervalSince1970: 13_700)
                )]).first { $0.processIdentifier == pid }
            },
                identity: { _ in nil }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: expectedURL, version: version)
            )

        guard case .absent = status else {
            return XCTFail("Unrelated helper must not fence recovery")
        }
    }

    @MainActor
    func testReceiptOwnerMetadataRetainsTrueUnknownOwnerAmbiguity() async throws {
        let expectedURL = try makeAmbientBundle(name: "Expected", build: "149")
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: expectedURL)
        )
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: try nativeDeliveryOwner(runtime: UUID(), bundleURL: expectedURL)
        )

        let status = NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { $0 == expectedURL },
                helper: { pid in
                ([self.runtimeHelper(
                    processIdentifier: receipt.owner.processIdentifier,
                    bundleURL: expectedURL,
                    launchDate: receipt.owner.processStartDate
                )]).first { $0.processIdentifier == pid }
            },
                identity: { _ in nil }
            )).observe(
                owner: receipt.owner,
                expected: .init(url: expectedURL, version: version)
            )

        guard case .unidentified = status else {
            return XCTFail("Possible owner must remain ambiguous")
        }
    }

    @MainActor
    func testNativeAgentResolutionStopsWhenClockReachesDeadlineBetweenChecks() async throws {
        let helperURL = try makeAmbientBundle(name: "Resolution Deadline Boundary", build: "148")
        let uptime = LockedTestValue<UInt64>(0)
        let helperReads = LockedTestValue(0)
        let target = await NativeAgentLauncher(dependencies: launcherTestDependencies(
                validate: { _ in
                    XCTFail("An expired resolution must not validate a helper")
                    return false
                },
                helpers: {
                    helperReads.withValue { $0 += 1 }
                    uptime.value = 50_000_000
                    return []
                },
                identity: { _ in nil },
                uptime: {
                    uptime.value
                },
                sleepUntil: { _ in XCTFail("An expired resolution must not sleep") }
            )).resolveTarget(
            expected: try XCTUnwrap(NativeAgentLauncher.ExpectedRuntime(url: helperURL)),
            deadline: 50_000_000
        )
        XCTAssertNil(target)
        XCTAssertEqual(helperReads.value, 1)
    }

    func testMaintenanceStopsAtStoreLockContention() async throws {
        let profileIdentifier = UUID()
        let fixture = try makeFixture(id: 81)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress, profileIdentifier: profileIdentifier
        )).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let url = profileURL(profileIdentifier)
        let original = try Data(contentsOf: url)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        try await CrossProcessLockTestFixture.withHeldLock(
            at: rootURL.appendingPathComponent("bridge-v9.lock"),
            readyURL: rootURL.appendingPathComponent("holder-ready")
        ) {
            await self.bridge.performMaintenance()
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
        XCTAssertEqual((profile["records"] as? [Any])?.count, 0)
    }

    @MainActor
    func testSeparateProcessStoreLockFencesAccess() async throws {
        let fixture = try makeFixture(id: 80)
        let readyURL = rootURL.appendingPathComponent("holder-ready")
        let lockURL = rootURL.appendingPathComponent("bridge-v9.lock")
        let temporaryURL = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try await CrossProcessLockTestFixture.withHeldLock(
            at: lockURL,
            readyURL: readyURL
        ) {
            try Data("active write".utf8).write(to: temporaryURL)
            guard case .unavailable = await self.bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            ) else { throw Failure.expectedValue }
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
            await self.bridge.performMaintenance()
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
            await self.bridge.performMaintenance(profileIdentifier: nil)
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
        }
        _ = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
        await bridge.performMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryURL.path))
    }
    #endif

    private func assertAdmissionRetryRequiresSynchronization(
        original: Fixture,
        retry: Fixture,
        admissionKind: ExtensionBridge.AdmissionKind,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let callbackProfileURL = defaultProfileURL
        let writes = LockedTestValue(0)
        let synchronizationAttempts = LockedTestValue(0)
        let failSynchronization = LockedTestValue(true)
        let writer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                writes.withValue { $0 += 1 }
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizationAttempts.withValue { $0 += 1 }
                XCTAssertEqual(url, callbackProfileURL, file: file, line: line)
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        guard case .unavailable = await writer.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Initial admission must require synchronization", file: file, line: line) }
        let originalData = try Data(contentsOf: defaultProfileURL)
        guard case .available(let snapshots) = await writer.list(profileIdentifier: nil),
              snapshots.count == 1,
              let snapshot = snapshots.values.first else {
            return XCTFail("Expected one visible admission", file: file, line: line)
        }

        for _ in 0..<2 {
            guard case .unavailable = await writer.enqueue(
                ingress: retry.ingress,
                profileIdentifier: nil
            ) else { return XCTFail("Admission retries must require synchronization", file: file, line: line) }
        }
        XCTAssertEqual(synchronizationAttempts.value, 3, file: file, line: line)
        failSynchronization.value = false
        let recovered = try accepted(await writer.enqueue(
            ingress: retry.ingress,
            profileIdentifier: nil
        ), file: file, line: line)
        XCTAssertEqual(recovered.admissionKind, admissionKind, file: file, line: line)
        XCTAssertEqual(recovered.handle, snapshot.handle, file: file, line: line)
        XCTAssertEqual(recovered.nativeDeliveryNonce, snapshot.nativeDeliveryNonce, file: file, line: line)
        XCTAssertEqual(recovered.revisions, original.ingress.authority.revisions, file: file, line: line)
        XCTAssertTrue(recovered.approvalRequired, file: file, line: line)
        XCTAssertEqual(synchronizationAttempts.value, 4, file: file, line: line)
        XCTAssertEqual(writes.value, 1, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalData, file: file, line: line)
    }

    private func makeBridge(
        clock: @escaping @Sendable () -> Date = { Date() },
        systemUptime: (@Sendable () -> TimeInterval)? = nil,
        continuousTime: (@Sendable () -> TimeInterval)? = nil,
        ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution = AuthorityTestNetworks.resolver.approvalResolution,
        configureIO: (inout ExtensionRequestStoreFiles.IO) -> Void = { _ in }
    ) -> ExtensionBridge {
        ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL,
            directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(
                clock: clock, systemUptime: systemUptime ?? configurationUptime, continuousTime: continuousTime,
                fileIO: approvalStoreIO(directoryBoundary: rootURL, configure: configureIO),
                ethereumNetworkResolver: ethereumNetworkResolver)
        ))
    }

    private func makeCompletionBridge(gate: ImmediateCompletionGate) -> ExtensionBridge {
        ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(
                clock: { [clock = clock!] in clock.date },
                fileIO: approvalStoreIO(directoryBoundary: rootURL),
                resolveImmediate: gate.resolve
            )
        ))
    }

    private final class ImmediateCompletionGate: Sendable {
        private let entered: XCTestExpectation
        private let released = DispatchGroup()
        private let isOpen = LockedTestValue(false)
        private let callCount = LockedTestValue(0)

        init(entered: XCTestExpectation) {
            self.entered = entered
            released.enter()
        }

        var calls: Int { callCount.value }

        func resolve(_ resolution: ImmediateResolution, _ request: SafariRequest) -> ResponseToExtension? {
            if case .ethereumChain = resolution {
                if callCount.increment() == 1 { entered.fulfill() }
                released.wait()
            }
            return resolution.response(for: request, networkResolver: AuthorityTestNetworks.resolver.resolution)
        }

        func open() {
            let shouldRelease = isOpen.withValue { value in
                guard !value else { return false }
                value = true
                return true
            }
            if shouldRelease { released.leave() }
        }
    }

    private final class SameChainLookupGate: Sendable {
        private let entered: XCTestExpectation
        private let expectedCalls: Int
        private let released = DispatchGroup()
        private let isOpen = LockedTestValue(false)
        private let callCount = LockedTestValue(0)

        init(entered: XCTestExpectation, expectedCalls: Int = 1) {
            self.entered = entered
            self.expectedCalls = expectedCalls
            released.enter()
        }

        var calls: Int { callCount.value }

        func resolve(_ chainId: Int) -> ApprovalNetworkResolution {
            if callCount.increment() <= expectedCalls { entered.fulfill() }
            released.wait()
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainId)
        }

        func open() {
            let shouldRelease = isOpen.withValue { value in
                guard !value else { return false }
                value = true
                return true
            }
            if shouldRelease { released.leave() }
        }
    }

    #if os(macOS)
    private func makeAmbientBundle(name: String, build: String) throws -> URL {
        let bundleURL = rootURL.appendingPathComponent(
            "\(name)-\(UUID().uuidString).app",
            isDirectory: true
        )
        let contentsURL = bundleURL.appendingPathComponent(
            "Contents",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: contentsURL,
            withIntermediateDirectories: true
        )
        let data = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "org.lil.wallet.ambient",
                "CFBundleShortVersionString": "1.0.99",
                "CFBundleVersion": build,
            ],
            format: .xml,
            options: 0
        )
        try data.write(
            to: contentsURL.appendingPathComponent("Info.plist"),
            options: .atomic
        )
        return bundleURL.standardizedFileURL
    }

    private func runtimeIdentity(
        processIdentifier: Int32,
        bundleURL: URL,
        launchDate: Date,
        workflowVersion: Int =
            ExtensionBridge.workflowVersion
    ) throws -> AmbientRuntimeIdentity {
        AmbientRuntimeIdentity(
            instanceIdentifier: UUID(),
            processIdentifier: processIdentifier,
            bundlePath: bundleURL.standardizedFileURL.path,
            version: try XCTUnwrap(
                AmbientRuntimeIdentity.bundleVersion(at: bundleURL)
            ),
            workflowVersion: workflowVersion,
            launchedAt: launchDate
        )
    }

    private func nativeDeliveryOwner(
        runtime: UUID = UUID(),
        bundleURL: URL
    ) throws -> NativeDeliveryOwner {
        let version = try XCTUnwrap(
            AmbientRuntimeIdentity.bundleVersion(at: bundleURL)
        )
        return try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: runtime,
            processIdentifier: 42,
            processStartDate: Date(timeIntervalSince1970: 1_800_000_000),
            bundleURL: bundleURL,
            marketingVersion: version.marketing,
            buildVersion: version.build
        ))
    }

    private func runtimeHelper(
        processIdentifier: Int32,
        bundleURL: URL,
        launchDate: Date,
        isRunning: @escaping @MainActor @Sendable () -> Bool = { true },
        requestQuit: @escaping @MainActor @Sendable () -> Bool = { false }
    ) -> NativeAgentLauncher.RuntimeHelper {
        NativeAgentLauncher.RuntimeHelper(
            processIdentifier: processIdentifier,
            bundleURL: bundleURL,
            processStartDate: launchDate,
            isRunning: isRunning,
            requestQuit: requestQuit
        )
    }
    #endif

    private var knownAuthority = [String: RequestAuthorityVersion]()

    private func profileFixture(_ fixture: Fixture, profileIdentifier: UUID?) throws -> Fixture {
        if case .ethereum(let body) = fixture.request.body, body.method == .signTransaction {
            try seedTransactionAuthority(configurationKey: fixture.request.configurationKey, profileIdentifier: profileIdentifier)
        }
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.ingress.canonicalData) as? [String: Any])
        raw["authority"] = try authorityVersion(fixture.request.configurationKey, profileIdentifier: profileIdentifier).json
        if fixture.ingress.replayOnly { raw["replayOnly"] = true }
        return try authorityFixture(raw)
    }

    private func authorityVersion(_ configurationKey: String, profileIdentifier: UUID? = nil) throws -> RequestAuthorityVersion {
        let key = (profileIdentifier?.uuidString ?? "default") + configurationKey
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date }, systemUptime: configurationUptime,
            fileIO: approvalStoreIO(directoryBoundary: rootURL)
        ))
        if case .snapshot(let snapshot) = store.configurationSnapshot(configurationKey: configurationKey, profileIdentifier: profileIdentifier) {
            knownAuthority[key] = snapshot.version
            return snapshot.version
        }
        return try XCTUnwrap(knownAuthority[key])
    }

    private func makeFixture(
        id: Int,
        name: String = "ecRecover",
        host: String = "wallet.example",
        configurationKey: String? = nil,
        enqueueAttempt: String? = nil,
        admissionDeadline: Date? = nil,
        message: String = "0x48656c6c6f",
        replayOnly: Bool = false
    ) throws -> Fixture {
        let configurationKey = configurationKey ?? "https://\(host)"
        var object: [String: Any] = [
            "id": id,
            "name": name,
            "provider": "ethereum",
            "host": host,
            "configurationKey": configurationKey,
            "enqueueAttempt": enqueueAttempt ?? attempt(for: id),
            "admissionDeadline": Int(
                (admissionDeadline ?? clock.date.addingTimeInterval(
                    ExtensionBridge.requestTTL
                )).timeIntervalSince1970 * 1_000
            ),
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": try authorityVersion(configurationKey).json,
            "body": [
                "address": "0x0000000000000000000000000000000000000042",
                "object": ["data": message],
            ],
        ]
        if replayOnly { object["replayOnly"] = true }
        let request = try XCTUnwrap(SafariRequest(json: object))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request,
            rawObject: object, responseOwner: testDocumentResponseOwner
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    private func makeConnectionFixture(id: Int, provider: InpageProvider, host: String) throws -> Fixture {
        let template = try makeFixture(id: id, name: "requestAccounts", host: host)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        raw["provider"] = provider.rawValue
        raw["name"] = provider == .ethereum ? "requestAccounts" : "connect"
        raw["body"] = provider == .ethereum
            ? ["address": "", "chainId": "0x1"]
            : ["publicKey": "", "object": [String: Any]()]
        return try authorityFixture(raw)
    }

    private func sameChainFixture(
        id: Int, chainId: String = "0x1", address: String, host: String = "wallet.example"
    ) throws -> Fixture {
        let template = try makeFixture(id: id, name: "switchEthereumChain", host: host)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        raw["body"] = ["address": address, "chainId": chainId, "object": ["chainId": chainId]]
        return try authorityFixture(raw)
    }

    @MainActor
    private final class StorageBroadcastSender: SignedTransactionBroadcasting {
        var calls = 0
        var ethereumOutcome: BroadcastResult?

        func broadcast(_ request: BroadcastRequest) async -> BroadcastResult {
            calls += 1
            switch request {
            case .ethereum(let signed, _, _):
                return ethereumOutcome ?? .accepted(EthereumSigner.transactionHash(signedTransaction: signed)!)
            case .solana(let signed, _, _, _, _):
                return .accepted(SolanaSigner.transactionSignature(signedTransaction: signed)!)
            }
        }
    }

    @MainActor
    private final class StorageExecutionProcessor: DappRequestProcessing {
        let broadcasts: Bool
        var calls = 0

        init(broadcasts: Bool) { self.broadcasts = broadcasts }

        func prepare(_ binding: ExtensionBridge.RequestBinding, catalog: WalletReviewCatalog?) async -> DappRequestPreparation {
            await requestProcessorForTesting().prepare(binding, catalog: catalog)
        }

        func execute(permit: ExtensionBridge.ApprovedExecutionPermit, signer: (any WalletSigning)?) async -> ApprovedExecutionResult {
            guard permit.consumeExecution() else { return .rollback }
            calls += 1
            if broadcasts {
                guard let signer, case .success(.broadcast(let signed)) = await signer.sign() else { return .rollback }
                return .broadcast(signed)
            }
            guard let completion = ApprovedCompletion.failure(.userRejected, permit: permit) else { return .rollback }
            return .completed(completion)
        }
    }

    @discardableResult
    private func seedTransactionAuthority(configurationKey: String, profileIdentifier: UUID? = nil,
                                          sender: WalletAccountDescriptor? = nil) throws -> String {
        let version = try authorityVersion(configurationKey, profileIdentifier: profileIdentifier)
        let url = profileURL(profileIdentifier)
        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        var origin = origins[configurationKey] as? [String: Any] ?? [
            "revisions": version.revisions.json,
            "ethereumChainId": "0x1",
        ]
        if origin["ethereumAccount"] == nil {
            let accountData = try PropertyListEncoder().encode(sender ?? authorityTestAccount())
            origin["ethereumAccount"] = try PropertyListSerialization.propertyList(from: accountData, format: nil)
            origins[configurationKey] = origin
            profile["origins"] = origins
            try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
                .write(to: url, options: .atomic)
        }
        return origin["ethereumChainId"] as? String ?? "0x1"
    }

    private func makeTransactionFixture(
        id: Int,
        host: String = "wallet.example",
        configurationKey: String? = nil,
        enqueueAttempt: String? = nil,
        admissionDeadline: Date? = nil,
        message: String = "0x",
        replayOnly: Bool = false,
        profileIdentifier: UUID? = nil,
        sender: WalletAccountDescriptor? = nil
    ) throws -> Fixture {
        let configurationKey = configurationKey ?? "https://\(host)"
        let account = sender ?? authorityTestAccount()
        let chainID = try seedTransactionAuthority(configurationKey: configurationKey, profileIdentifier: profileIdentifier, sender: account)
        let template = try makeFixture(
            id: id, host: host, configurationKey: configurationKey,
            enqueueAttempt: enqueueAttempt, admissionDeadline: admissionDeadline,
            message: message, replayOnly: replayOnly
        )
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: template.ingress.canonicalData) as? [String: Any])
        if let profileIdentifier { raw["authority"] = try authorityVersion(configurationKey, profileIdentifier: profileIdentifier).json }
        raw["name"] = "signTransaction"
        raw["body"] = [
            "address": account.normalizedAddress,
            "chainId": chainID,
            "object": ["from": account.normalizedAddress,
                       "to": "0x0000000000000000000000000000000000000001",
                       "nonce": "0x0", "gas": "0x5208", "gasPrice": "0x1",
                       "value": "0x0", "data": message],
        ]
        if replayOnly { raw["replayOnly"] = true }
        return try authorityFixture(raw)
    }

    private final class ReviewedExecution: Sendable {
        let permit: ExtensionBridge.ApprovedExecutionPermit
        let completion: ApprovedCompletion
        let approval: ResolvedDappApproval
        let broadcast: PreparedBroadcast?
        let recovery: ApprovedCompletion?
        private let storedDispatch = Mutex<ExtensionBridge.BroadcastDispatchPermit?>(nil)
        var dispatch: ExtensionBridge.BroadcastDispatchPermit? {
            get { storedDispatch.withLock { $0 } }
            set { storedDispatch.withLock { $0 = newValue } }
        }

        init(
            permit: ExtensionBridge.ApprovedExecutionPermit,
            completion: ApprovedCompletion,
            approval: ResolvedDappApproval,
            broadcast: PreparedBroadcast? = nil,
            recovery: ApprovedCompletion? = nil
        ) {
            self.permit = permit
            self.completion = completion
            self.approval = approval
            self.broadcast = broadcast
            self.recovery = recovery
        }

        var request: SafariRequest { permit.request }
        var executionDeadline: Date { permit.executionDeadline }
        var authority: ExtensionBridge.ExecutionAuthority { permit.authority }
        var handle: RequestHandle { permit.handle }
        var response: ResponseToExtension { completion.response(for: permit)! }
        var recoveryResponse: ResponseToExtension { recovery!.response(for: permit)! }
        func releaseLease() { permit.releaseLease() }
    }

    private static func preparedTransactionForStorage(_ action: SendTransactionAction) -> Transaction {
        var transaction = action.transaction
        transaction.nonce = transaction.nonce ?? "0x0"
        transaction.gas = transaction.gas ?? "0x5208"
        let fee = transaction.feeIntent.preparedFee ?? .legacy(gasPrice: 1)
        transaction.replacePreparedFee(fee, provenance: .init(source: .dapp, for: fee))
        transaction.currentBaseFeePerGas = 0
        return transaction
    }

    @MainActor
    private static func popupNonceReview(_ consent: ReviewConsent) throws -> ExtensionBridge.TransactionNonceReview {
        guard case .transaction(let execution) = consent.decision else { throw Failure.expectedValue }
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [execution.approvedAccount.specificAccount])
        return (consent.binding, execution, try XCTUnwrap(ReplacementNonce.catalogDigest(catalog)))
    }

    @MainActor
    private static func reviewedConsent(
        _ snapshot: ExtensionBridge.Snapshot,
        approvedAt: Date,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil,
        manualNonce: String? = nil,
        preflightDeadline: ContinuousClock.Instant? = TransactionApprovalOperations.decisionDeadline(for: .now),
        nativeReceipt: NativeDeliveryReceipt? = nil
    ) throws -> ReviewConsent {
        let request = try XCTUnwrap(snapshot.request)
        let descriptors = accounts ?? request.authorizedAccount.map { [$0] } ?? []
        let catalog = WalletReviewCatalog(
            identity: .init(generation: nil, catalogData: Data()),
            orderedAccounts: descriptors.map(\.specificAccount)
        )
        let ethereumNetworkResolver: @Sendable (Int) -> ApprovalNetworkResolution = { chainID in
            if case .ethereum(let body) = request.body, body.method == .addEthereumChain {
                return .missing
            }
            return AuthorityTestNetworks.resolver.approvalResolution(chainId: chainID)
        }
        let processor = requestProcessorForTesting(ethereumNetworkResolver: ethereumNetworkResolver)
        guard case .approval(let intent) = prepareRequestSynchronouslyForTesting(processor, binding:
            try XCTUnwrap(snapshot.requestBinding), catalog: catalog, ethereumNetworkResolver: ethereumNetworkResolver
        ) else { throw Failure.expectedValue }
        let action = intent.action
        let decision: DappApprovalDecision
        switch action {
        case .selectAccount, .switchAccount:
            decision = .accountSelection(.init(accounts: descriptors, ethereumNetwork: AuthorityTestNetworks.withChainIdHex(chainID)))
        case .approveMessage(let message):
            decision = .message(.init(
                approvedAccount: .init(walletID: message.walletId, account: message.account),
                solanaCluster: message.solanaClusterOptions == nil ? nil : .mainnetBeta
            ))
        case .approveTransaction(let transaction):
            var prepared = Self.preparedTransactionForStorage(transaction)
            if let automaticNonce { prepared.setSuggestedNonce(automaticNonce) }
            if let manualNonce { prepared.nonce = manualNonce }
            if let preflightDeadline { prepared.recordPreflight(on: transaction.chain, deadline: preflightDeadline) }
            decision = .transaction(try XCTUnwrap(DappApprovalDecision.TransactionExecution(
                prepared, reviewedNetwork: transaction.resolvedNetwork,
                approvedAccount: .init(walletID: transaction.walletId, account: transaction.account)
            )))
        case .addEthereumChain: decision = .addEthereumChain
        }
        return try reviewConsentForTesting(
            snapshot: snapshot, action: action, decision: decision,
            approvedAt: approvedAt, nativeReceipt: nativeReceipt ?? snapshot.nativeDeliveryReceipt
        )
    }

    @MainActor
    private func reviewedApproval(
        _ claim: ExtensionBridge.ApprovalClaim,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil
    ) throws -> ResolvedDappApproval {
        let store = removalStore()
        guard case .found(let snapshot) = store.load(handle: claim.handle) else { throw Failure.expectedValue }
        let approvedAt: Date
        if case .native(let value, _) = claim.authority { approvedAt = value }
        else { approvedAt = clock.date }
        let consent: ReviewConsent
        if case .native = claim.authority {
            consent = try XCTUnwrap(nativeClaimConsents.value.first(where: { $0.claim == claim })?.consent)
        } else {
            consent = try Self.reviewedConsent(snapshot, approvedAt: approvedAt, accounts: accounts, chainID: chainID, automaticNonce: automaticNonce)
        }
        let descriptors = accounts ?? claim.request.authorizedAccount.map { [$0] } ?? []
        return try consent.resolve(
            context: approvalResolutionContextForTesting(
                action: consent.intent.action,
                decision: consent.decision,
                accounts: descriptors.map(\.specificAccount)
            )
        ).get()
    }

    @MainActor
    private func reviewedExecution(
        _ claim: ExtensionBridge.ApprovalClaim,
        accounts: [WalletAccountDescriptor]? = nil,
        chainID: String = "0x1",
        automaticNonce: String? = nil,
        in configuredStore: ExtensionRequestFileStore? = nil
    ) async throws -> ReviewedExecution {
        let store = configuredStore ?? removalStore()
        let resolved = try reviewedApproval(claim, accounts: accounts, chainID: chainID, automaticNonce: automaticNonce)
        guard claim.adoptForExecution(),
              case .authorized(let permit) = store.authorize(claim: claim, approval: resolved),
              permit.consumeExecution() else { throw Failure.expectedValue }
        let completion: ApprovedCompletion
        var broadcast: PreparedBroadcast?
        switch permit.approval.kind {
        case .accountSelection:
            completion = try XCTUnwrap(ApprovedCompletion.accountSelection(permit: permit))
        case .addEthereumChain:
            completion = try XCTUnwrap(ApprovedCompletion.chainAdded(permit: permit))
        case .signing:
            switch try await walletSigningOutputForTesting(permit: permit, clock: { [clock = clock!] in clock.date }) {
            case .response(let signed):
                completion = signed
            case .broadcast(let signed):
                broadcast = signed
                completion = try XCTUnwrap(broadcast?.recoveryCompletion(for: permit))
            }
        }
        return ReviewedExecution(
            permit: permit, completion: completion, approval: resolved,
            broadcast: broadcast, recovery: broadcast?.recoveryCompletion(for: permit)
        )
    }

    @MainActor
    private func completeApprovedSelection(handle: RequestHandle, accounts: [WalletAccountDescriptor], chainID: String = "0x1") async throws -> ExtensionBridge.StoreMutationResult {
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, accounts: accounts, chainID: chainID)
        return await completeReviewedExecution(execution)
    }

    private func prepareReviewedBroadcast(
        _ execution: ReviewedExecution,
        in writer: ExtensionBridge? = nil
    ) async -> ExtensionBridge.StoreMutationResult {
        guard let broadcast = execution.broadcast else { return .ownershipLost }
        switch await (writer ?? bridge).prepareBroadcast(permit: execution.permit, broadcast: broadcast) {
        case .prepared(let dispatch):
            execution.dispatch = dispatch
            return .persisted
        case .notSubmitted: return .persisted
        case .ownershipLost: return .ownershipLost
        case .retryablePersistenceFailure: return .retryablePersistenceFailure
        }
    }

    private func prepareReviewedBroadcast(
        _ execution: ReviewedExecution,
        in writer: ExtensionRequestFileStore
    ) -> ExtensionBridge.StoreMutationResult {
        guard let broadcast = execution.broadcast else { return .ownershipLost }
        switch writer.prepareBroadcast(permit: execution.permit, broadcast: broadcast) {
        case .prepared(let dispatch):
            execution.dispatch = dispatch
            return .persisted
        case .notSubmitted: return .persisted
        case .ownershipLost: return .ownershipLost
        case .retryablePersistenceFailure: return .retryablePersistenceFailure
        }
    }

    private func completeReviewedExecution(
        _ execution: ReviewedExecution,
        result: ApprovedCompletion? = nil,
        in writer: ExtensionRequestFileStore
    ) -> ExtensionBridge.StoreMutationResult {
        writer.completeWithoutNetworkContentionForTesting(permit: execution.permit, result: result ?? execution.completion)
    }

    private func completeReviewedExecution(
        _ execution: ReviewedExecution,
        result: ApprovedCompletion? = nil,
        in writer: ExtensionBridge? = nil
    ) async -> ExtensionBridge.StoreMutationResult {
        await (writer ?? bridge).complete(permit: execution.permit, result: result ?? execution.completion)
    }

    private func recordNativeDelivery(handle: RequestHandle) async throws -> ExtensionBridge.StoreMutationResult {
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            throw Failure.expectedValue
        }
        let runtime = snapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier ?? UUID()
        return await bridge.recordNativeDeliveryReceipt(
            handle: handle,
            nativeDeliveryNonce: snapshot.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: runtime)
        )
    }

    private func nativeConsent(
        handle: RequestHandle,
        approvedAt: Date,
        receipt: NativeDeliveryReceipt? = nil
    ) async throws -> ReviewConsent {
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            throw Failure.expectedValue
        }
        return try await Self.reviewedConsent(snapshot, approvedAt: approvedAt, nativeReceipt: receipt)
    }

    private func claimDeliveredNativeExecution(
        in store: ExtensionBridge,
        handle: RequestHandle,
        approvedAt: Date
    ) async -> ExtensionBridge.NativeExecutionClaimResult {
        let snapshot: ExtensionBridge.Snapshot
        switch await store.load(handle: handle) {
        case .found(let value): snapshot = value
        case .missing: return .missing
        case .unavailable: return .unavailable
        }
        if snapshot.phase == .responded { return .responded }
        guard let receipt = snapshot.nativeDeliveryReceipt else { return .ownershipLost }
        guard let consent = try? await Self.reviewedConsent(snapshot, approvedAt: approvedAt, nativeReceipt: receipt) else {
            XCTFail("Expected a reviewable native request")
            return .ownershipLost
        }
        let result = await store.claimNativeExecution(consent: consent)
        if case .claimed(let claim) = result {
            nativeClaimConsents.withValue { $0.append((claim, consent)) }
        }
        return result
    }

    private func nativeApproval(
        _ claim: ExtensionBridge.ApprovalClaim
    ) throws -> (approvedAt: Date, context: NativeExecutionContext) {
        guard case .native(let approvedAt, let context) = claim.authority else {
            throw Failure.expectedValue
        }
        return (approvedAt, context)
    }

    @MainActor
    private func makeExecutableNativePermit(
        id: Int
    ) async throws -> (
        request: SafariRequest,
        handle: RequestHandle,
        permit: ReviewedExecution
    ) {
        let fixture = try makeTransactionFixture(id: id)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let nativeClaim: ExtensionBridge.ApprovalClaim
        switch await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date) {
        case .claimed(let value):
            nativeClaim = value
        case .ownershipLost, .executing, .responded, .missing, .unavailable, .reviewRequired:
            throw Failure.expectedValue
        }
        let permit = try await reviewedExecution(nativeClaim)
        return (
            fixture.request,
            handle,
            permit
        )
    }

    private func makeManualFixture(
        id: Int,
        enqueueAttempt: String,
        latestConfigurations: [[String: Any]]? = nil,
        host: String = "wallet.example",
        configurationKey: String = "https://wallet.example",
        admissionDeadline: Date? = nil
    ) throws -> Fixture {
        let body: [String: Any] = latestConfigurations.map { ["latestConfigurations": $0] } ?? [:]
        let object: [String: Any] = [
            "id": id,
            "name": "switchAccount",
            "provider": "unknown",
            "host": host,
            "configurationKey": configurationKey,
            "enqueueAttempt": enqueueAttempt,
            "admissionDeadline": Int(
                (admissionDeadline ?? clock.date.addingTimeInterval(
                    ExtensionBridge.requestTTL
                )).timeIntervalSince1970 * 1_000
            ),
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": try authorityVersion(configurationKey).json,
            "body": body,
        ]
        let request = try XCTUnwrap(SafariRequest(json: object))
        guard case .accepted(let ingress) = ExtensionBridge.dappIngressResult(
            request: request,
            rawObject: object, responseOwner: testDocumentResponseOwner
        ) else { throw Failure.expectedValue }
        return Fixture(request: request, ingress: ingress)
    }

    private func recoveryRequests(
        _ result: ExtensionBridge.RecoveryRequestsResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [RecoveryRequest] {
        guard case .available(let page) = result else {
            XCTFail("Expected recovery requests", file: file, line: line)
            throw Failure.expectedValue
        }
        return page
    }

    private func attempt(for id: Int) -> String {
        let suffix = String(id, radix: 16)
        return String(repeating: "0", count: 32 - suffix.count) + suffix
    }

    private func accepted(
        _ result: ExtensionBridge.EnqueueResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (
        handle: RequestHandle,
        approvalRequired: Bool,
        revisions: ProviderRevisions,
        admissionKind: ExtensionBridge.AdmissionKind,
        nativeDeliveryNonce: NativeDeliveryNonce
    ) {
        guard case .accepted(
            let handle,
            let approvalRequired,
            let revisions,
            let admissionKind,
            let nativeDeliveryNonce
        ) = result else {
            XCTFail("Expected accepted enqueue", file: file, line: line)
            throw Failure.expectedValue
        }
        return (
            handle,
            approvalRequired,
            revisions.version.revisions,
            admissionKind,
            nativeDeliveryNonce
        )
    }

    private func approvalClaim(
        _ result: ExtensionBridge.ApprovalClaimResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> ExtensionBridge.ApprovalClaim {
        guard case .claimed(let claim) = result else {
            XCTFail("Expected claim", file: file, line: line)
            throw Failure.expectedValue
        }
        return claim
    }

    private var largeResponseResult: String {
        String(repeating: "a", count: ExtensionBridge.maximumPayloadBytes - 1024)
    }

    private func largeResponse(for request: SafariRequest) -> ResponseToExtension {
        largeImmediateResolution(for: request).response(for: request)!
    }

    private func fillCompletedByteCapacity(
        startingID: Int = 0,
        host: String? = nil
    ) async throws -> [(fixture: Fixture, handle: RequestHandle)] {
        var completed = [(fixture: Fixture, handle: RequestHandle)]()
        for id in startingID..<(startingID + 64) {
            var fixture = try makeFixture(id: id, host: host ?? "capacity-\(id).example")
            var result = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
            if case .unauthorized = result {
                fixture = try makeFixture(id: id, host: host ?? "capacity-\(id).example")
                result = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
            }
            if case .rejected = result { return completed }
            let handle = try accepted(result).handle
            let completion = await bridge.completeImmediate(
                handle: handle,
                resolution: largeImmediateResolution(for: fixture.request)
            )
            XCTAssertEqual(completion, .persisted)
            completed.append((fixture, handle))
        }
        XCTFail("Expected bounded completed-response byte capacity")
        throw Failure.expectedValue
    }

    private func immediateResolution(for request: SafariRequest) -> ImmediateResolution {
        if case .ethereum(let body) = request.body, body.method == .ecRecover {
            return .ethereumRecoveredAddress("0xsigned")
        }
        return .failure(.userRejected)
    }

    private func response(for request: SafariRequest) -> ResponseToExtension {
        immediateResolution(for: request).response(for: request)!
    }

    private func largeImmediateResolution(for request: SafariRequest) -> ImmediateResolution {
        .failure(.init(message: largeResponseResult, code: -32_000))
    }

    private func responseJSON(
        _ result: ExtensionBridge.ResponseReadResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [String: Any] {
        guard case .response(let response) = result else {
            XCTFail("Expected response", file: file, line: line)
            throw Failure.expectedValue
        }
        return try XCTUnwrap(response["response"] as? [String: Any], file: file, line: line)
    }

    private var defaultProfileURL: URL {
        profileURL(nil)
    }

    private var revocationLedgerURL: URL {
        rootURL.appendingPathComponent("wallet-authority-revocations.state")
    }

    private func storedRevocationLedger() throws -> WalletAuthorityRevocationLedger {
        try XCTUnwrap(WalletAuthorityRevocationLedger.decode(Data(contentsOf: revocationLedgerURL)))
    }

    private func profileURL(_ profileIdentifier: UUID?) -> URL {
        let name = profileIdentifier?.uuidString.lowercased() ?? "default"
        return rootURL
            .appendingPathComponent("profiles-v9", isDirectory: true)
            .appendingPathComponent(name)
            .appendingPathExtension("state")
    }

    private func operationLockURL(_ handle: RequestHandle) -> URL {
        let profile = handle.profileIdentifier?.uuidString.lowercased() ?? "default"
        return rootURL
            .appendingPathComponent("operation-locks-v9", isDirectory: true)
            .appendingPathComponent("\(profile)-\(handle.token.rawValue)")
            .appendingPathExtension("lock")
    }

    private func firstStoredCreatedAt() throws -> Date {
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        return try XCTUnwrap(records.first?["createdAt"] as? Date)
    }

    private func mutateStoredPermissions(
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        var profile = try storedProfile()
        var origins = try XCTUnwrap(profile["origins"] as? [String: Any])
        try mutation(&origins)
        profile["origins"] = origins
        let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
        try data.write(to: defaultProfileURL, options: .atomic)
    }

    private func mutateFirstStoredRecord(
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        var profile = try storedProfile()
        var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        guard !records.isEmpty else { throw Failure.expectedValue }
        try mutation(&records[0])
        profile["records"] = records
        let data = try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .binary,
            options: 0
        )
        try data.write(to: defaultProfileURL, options: .atomic)
    }

    private func bodyData(for ingress: ExtensionBridge.Ingress) throws -> Data {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: ingress.canonicalData) as? [String: Any])
        return try XCTUnwrap(ExtensionBridge.payloadData(try XCTUnwrap(object["body"] as? [String: Any]), options: [.sortedKeys]))
    }

    private func firstStoredBody(_ state: String) throws -> Data {
        let request = try XCTUnwrap(firstStoredState(state)["request"] as? [String: Any])
        return try XCTUnwrap(request["bodyData"] as? Data)
    }

    private func firstStoredState(_ name: String) throws -> [String: Any] {
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        let state = try XCTUnwrap(records.first?["state"] as? [String: Any])
        return try XCTUnwrap(state[name] as? [String: Any])
    }

    private func assertStoredProfileUnavailableAndUnchanged(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let original = try Data(contentsOf: defaultProfileURL)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .unavailable = await observer.list(profileIdentifier: nil) else {
            return XCTFail("Expected malformed profile to be unavailable", file: file, line: line)
        }
        guard case .unavailable = await observer.enqueue(
            ingress: try makeFixture(id: 734, name: "requestAccounts").ingress,
            profileIdentifier: nil
        ) else {
            return XCTFail("Expected admission to preserve malformed profile", file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original, file: file, line: line)
    }

    private func firstStoredNativeApproval(_ state: String) throws -> [String: Any] {
        let payload = try firstStoredState(state)
        let approval = try XCTUnwrap(payload["approval"] as? [String: Any])
        let native = try XCTUnwrap(
            approval["native"] as? [String: Any]
        )
        return try XCTUnwrap(native["_0"] as? [String: Any])
    }

    private func mutateFirstStoredState(
        _ name: String,
        _ mutation: (inout [String: Any]) throws -> Void
    ) throws {
        try mutateFirstStoredRecord { record in
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var payload = try XCTUnwrap(state[name] as? [String: Any])
            try mutation(&payload)
            state[name] = payload
            record["state"] = state
        }
    }

    private func storedProfile() throws -> [String: Any] {
        let data = try Data(contentsOf: defaultProfileURL)
        return try XCTUnwrap(PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any])
    }
}

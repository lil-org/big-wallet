import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestCapacityTests: StoredRequestTestCase {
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
        useSimulatedUptime()
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 62_000)
        clock.advance(to: clock.date.addingTimeInterval(3_601))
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
                preserving: [key: .init(revisions: ExtensionRequestProfile.revisions(ethereum: 1, solana: 0))],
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
                XCTAssertNotNil(readable.version.ethereumNonceEpoch)
                XCTAssertEqual(revoked.version, RequestAuthorityVersion(
                    context: readable.version.context, revisions: readable.version.revisions
                ))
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

    func testRetainedByteCapacityProtectsCompletedDeduplicationWindowThenEvicts() async throws {
        useSimulatedUptime()
        let retained = try await fillCompletedByteCapacity()
        XCTAssertGreaterThan(retained.count, ExtensionBridge.maximumRetainedRequests)
        let oldest = try XCTUnwrap(retained.first)
        clock.advance(to: clock.date.addingTimeInterval(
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
            handle: oldest.handle, configurationKey: oldest.fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((protectedResponse["error"] as? [String: Any])?["message"] as? String, largeResponseResult)

        clock.setDate(clock.date.addingTimeInterval(1))
        guard case .rejected = await bridge.enqueue(ingress: replacementFixture.ingress, profileIdentifier: nil) else {
            return XCTFail("A wall-clock jump must not permit eviction inside the elapsed retry window")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
        clock.advanceUptime(by: 1_000_000_000)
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
        useSimulatedUptime()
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

        clock.advance(to: clock.date.addingTimeInterval(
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
        useSimulatedUptime()
        let firstWave = try await fillCompletedByteCapacity()
        clock.advance(to: clock.date.addingTimeInterval(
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
        useSimulatedUptime()
        let completed = try await fillCompletedByteCapacity(startingID: 10)
        clock.advance(to: clock.date.addingTimeInterval(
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
        useSimulatedUptime()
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
            handle: pendingHandle, configurationKey: pending.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((rejection["error"] as? [String: Any])?["code"] as? Int, 4001)
        let retry = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, pendingHandle)
        XCTAssertFalse(retry.approvalRequired)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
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
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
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
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((rejection["error"] as? [String: Any])?["code"] as? Int, 4001)
        XCTAssertNil(rejection["result"])
    }

    private func authorityOriginsAtByteLimit(
        preserving retained: [String: ExtensionRequestProfile.OriginState],
        fillerAccount: WalletAccountDescriptor? = nil
    ) throws -> [String: ExtensionRequestProfile.OriginState] {
        func originKey(_ index: Int, length: Int) -> String {
            "https://site-\(index).".padding(toLength: length, withPad: "a", startingAt: 0)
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
        useSimulatedUptime()
        let connected = authorityTestAccount()
        _ = try await grantAuthority(connected, id: 61_410, host: "connected.example")
        clock.advance(to: clock.date.addingTimeInterval(3_601))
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
}

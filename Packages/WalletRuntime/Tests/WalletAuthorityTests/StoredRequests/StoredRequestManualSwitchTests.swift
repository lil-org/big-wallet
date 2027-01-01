import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestManualSwitchTests: StoredRequestTestCase {
    func testManualSwitchReplayKeepsNativeAuthorityAndOriginalHandle() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 404, chainId: "0xa")
        let authority = try await removalSnapshot()
        let attempt = String(repeating: "e", count: 32)
        let original = try makeManualFixture(
            id: 405,
            enqueueAttempt: attempt
        )

        let admitted = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let replay = try accepted(await bridge.enqueue(
            ingress: original.ingress,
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
            enqueueAttempt: attempt(for: 410)
        )
        let second = try makeManualFixture(
            id: 411,
            enqueueAttempt: attempt(for: 411)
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
            enqueueAttempt: attempt(for: 412)
        )
        let first = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let next = try makeManualFixture(
            id: 413,
            enqueueAttempt: attempt(for: 413)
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
            enqueueAttempt: original.request.enqueueAttempt
        )
        guard case .rejected = await observer.enqueue(
            ingress: mismatchedAttempt.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Exact-attempt mismatches must still be rejected") }
    }

    func testCompletedManualSwitchCoalescesUntilItsResponseIsAcknowledged() async throws {
        let original = try makeManualFixture(
            id: 415,
            enqueueAttempt: attempt(for: 415)
        )
        let first = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let completion = await bridge.completeImmediate(handle: first.handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let next = try makeManualFixture(
            id: 416,
            enqueueAttempt: attempt(for: 416)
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
            enqueueAttempt: attempt(for: 417)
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
            enqueueAttempt: attempt(for: 421)
        )
        _ = try accepted(await bridge.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ))
        let expired = try makeManualFixture(
            id: 422,
            enqueueAttempt: attempt(for: 422),
            admissionDeadline: clock.date.addingTimeInterval(-1)
        )
        guard case .expired = await bridge.enqueue(
            ingress: expired.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expired new intent must not acquire a stored handle") }
    }

    @MainActor
    func testManualSwitchCapacityPreservesCompletedSelectionsAndCoalescesWhenFull() async throws {
        var handles = [RequestHandle]()
        for id in 470..<(470 + ExtensionBridge.maximumRequests) {
            let manual = try makeManualFixture(
                id: id,
                enqueueAttempt: attempt(for: id),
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
        XCTAssertTrue(requests.allSatisfy { $0.phase == .responded })
        let acknowledged = await bridge.acknowledgeResponse(
            handle: handles[0], configurationKey: "https://wallet470.example", access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        _ = try accepted(await bridge.enqueue(ingress: incoming.ingress, profileIdentifier: nil))
    }

    func testExpiredManualSwitchesFreeCapacityAndRecoverInBoundedPagesAfterRollback() async throws {
        useSimulatedUptime()
        let start = clock.date
        func manual(_ id: Int, site: Int) throws -> Fixture {
            let host = "site-\(site).example"
            return try makeManualFixture(id: id, enqueueAttempt: attempt(for: id),
                                         host: host, configurationKey: "https://\(host)")
        }
        var original = [RequestHandle]()
        for index in 0..<ExtensionBridge.maximumRequests {
            let fixture = try manual(80_400 + index, site: index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let result = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(result, .persisted)
            original.append(handle)
        }
        clock.setDate(start.addingTimeInterval(ExtensionBridge.responseExpiry))
        let expired = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertTrue(expired.isEmpty)
        let next = try manual(80_420, site: 0)
        let fresh = try accepted(await bridge.enqueue(ingress: next.ingress, profileIdentifier: nil))
        XCTAssertEqual(fresh.admissionKind, .new)
        XCTAssertTrue(fresh.approvalRequired)
        let completed = await bridge.completeImmediate(handle: fresh.handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completed, .persisted)

        clock.setDate(start)
        let repeated = try manual(80_421, site: 0)
        let coalesced = try accepted(await bridge.enqueue(ingress: repeated.ingress, profileIdentifier: nil))
        XCTAssertEqual(coalesced.admissionKind, .coalesced)
        XCTAssertEqual(coalesced.handle, fresh.handle)
        let first = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(first.map(\.handle), original)
        let acknowledged = await bridge.acknowledgeResponse(
            handle: original[0], configurationKey: next.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        let second = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(second.map(\.handle), Array(original.dropFirst()) + [fresh.handle])
    }

    func testPendingManualSwitchesReachCapacityBeforeGenericActiveLimit() async throws {
        for id in 800..<809 {
            let manual = try makeManualFixture(
                id: id,
                enqueueAttempt: attempt(for: id),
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
        useSimulatedUptime()
        let manual = try makeManualFixture(
            id: 810,
            enqueueAttempt: attempt(for: 810)
        )
        let handle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let completed = try await completeApprovedSelection(handle: handle, accounts: [authorityTestAccount()])
        XCTAssertEqual(completed, .persisted)
        clock.setDate(clock.date.addingTimeInterval(0.125))
        let ordinary = try await fillCompletedByteCapacity(startingID: 100)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew))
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
}

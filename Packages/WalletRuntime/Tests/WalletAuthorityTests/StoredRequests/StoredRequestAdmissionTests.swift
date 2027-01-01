import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestAdmissionTests: StoredRequestTestCase {
    func testAdmissionRejectsPayloadThatExceedsLimitAfterAuthorityBinding() async throws {
        let pinned = try makeFixture(id: 60_060)
        let pinnedHandle = try accepted(await bridge.enqueue(ingress: pinned.ingress, profileIdentifier: nil)).handle
        guard case .snapshot(var current) = await bridge.configurationSnapshot(
            configurationKey: pinned.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected authority") }
        let originalEpoch = try XCTUnwrap(current.version.ethereumNonceEpoch)
        for id in 60_061...60_069 {
            guard case .revoked(let next) = await bridge.revoke(
                configurationKey: pinned.request.configurationKey, provider: .solana,
                attempt: attempt(for: id), expected: current.version, profileIdentifier: nil
            ) else { return XCTFail("Expected Solana revision to advance") }
            current = next
        }
        XCTAssertEqual(current.version.revisions.solana, 9)
        let template = try makeFixture(id: 60_070)
        var raw = template.ingress.canonicalPayload.json
        raw["body"] = ["address": "", "object": ["message": ""]]
        raw["authority"] = ["context": current.version.context, "revisions": current.version.revisions.json] as [String: Any]
        let emptySize = try XCTUnwrap(ExtensionBridge.payloadData(raw, options: [.sortedKeys])).count
        let paddingCount = ExtensionBridge.maximumPayloadBytes - emptySize
        raw["body"] = ["address": "", "object": ["message": String(repeating: "x", count: paddingCount)]]
        let oversizedAfterBinding = try authorityFixture(raw)
        XCTAssertEqual(try XCTUnwrap(ExtensionBridge.payloadData(oversizedAfterBinding.ingress.canonicalPayload.json, options: [.sortedKeys])).count, ExtensionBridge.maximumPayloadBytes)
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
        XCTAssertEqual(advanced.version, boundVersion)
        XCTAssertEqual(readable.version, RequestAuthorityVersion(context: advanced.version.context,
            revisions: advanced.version.revisions, ethereumNonceEpoch: originalEpoch))

        raw["body"] = ["address": "", "object": ["message": String(repeating: "x", count: paddingCount - 1)]]
        let exactlyAtLimitAfterBinding = try authorityFixture(raw)
        let admitted = try accepted(await bridge.enqueue(
            ingress: exactlyAtLimitAfterBinding.ingress, profileIdentifier: nil
        ))
        guard case .found(let snapshot) = await bridge.load(handle: admitted.handle) else {
            return XCTFail("A bound payload exactly at the limit must remain readable")
        }
        XCTAssertEqual(snapshot.request?.authority, boundVersion)
    }

    func testWorkflowPolicyIsV4AndPrivateBrowsingRemainsUnsupported() async throws {
        XCTAssertEqual(ExtensionBridge.workflowVersion, 5)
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
        var object = fixture.ingress.canonicalPayload.json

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
        var changedAuthority = original.ingress.canonicalPayload.json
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

    func testAuthorityOriginLengthIsBoundedBeforeAllocatingRows() async throws {
        let origin = "file:///tmp/" + String(repeating: "a", count: 4_096)
        guard case .unavailable = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: nil) else {
            return XCTFail("Oversized origin must not allocate authority state")
        }
        let fixture = try makeFixture(id: 500)
        XCTAssertEqual((try storedProfile()["origins"] as? [String: Any])?.count, 0)
        XCTAssertEqual(fixture.ingress.authority.revisions.ethereum, 0)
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

    func testRecoveryBoundsDistinctCompletedSitesInsteadOfRepeatedReplies() async throws {
        let older = try makeFixture(id: 80_300, host: "older.example")
        let first = try accepted(await bridge.enqueue(ingress: older.ingress, profileIdentifier: nil)).handle
        let rejected = await bridge.reject(handle: first)
        XCTAssertEqual(rejected, .persisted)
        for index in 0..<ExtensionBridge.maximumRetainedRequests {
            let input = try makeFixture(id: 80_301 + index, host: "busy.example")
            let handle = try accepted(await bridge.enqueue(ingress: input.ingress, profileIdentifier: nil)).handle
            let result = await bridge.reject(handle: handle)
            XCTAssertEqual(result, .persisted)
        }
        let page = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(page.map(\.configurationKey), ["https://busy.example", "https://older.example"])
        XCTAssertTrue(page.allSatisfy { $0.phase == .responded && !$0.manual })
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
}

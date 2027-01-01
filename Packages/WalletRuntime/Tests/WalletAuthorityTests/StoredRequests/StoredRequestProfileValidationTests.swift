import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestProfileValidationTests: StoredRequestTestCase {
    @MainActor
    func testStoredTransferRejectsReviewNoncesOutsideTheirPhase() async throws {
        let fixture = try makeTransactionFixture(id: 735)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x11")
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let returned = await bridge.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        let pending = try Data(contentsOf: defaultProfileURL)
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        let nonce = try XCTUnwrap(records.first?["replacementNonce"])

        let rejected = await bridge.reject(handle: handle)
        XCTAssertEqual(rejected, .persisted)
        let completed = try Data(contentsOf: defaultProfileURL)
        try await assertInvalidField("claimedReviewNonce", value: nonce, in: pending)
        try await assertInvalidField("replacementNonce", value: nonce, in: completed)
        try await assertInvalidField("claimedReviewNonce", value: nonce, in: completed)
    }

    @MainActor
    func testActiveTransferRejectsCompletionEvidence() async throws {
        let fixture = try makeTransactionFixture(id: 736)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let pending = try Data(contentsOf: defaultProfileURL)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let claimed = try Data(contentsOf: defaultProfileURL)
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        let checkpoint = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(checkpoint, .persisted)
        _ = try firstStoredState("broadcastPrepared")
        let prepared = try Data(contentsOf: defaultProfileURL)

        let deadline = fixture.request.admissionDeadline
        let retention = EthereumNonceJournal.ReceiptRetention(admissionDeadline: deadline, protectedAtUptime: 1)
        let settlement = ExtensionRequestProfile.Record.PendingEthereumSettlement(
            settlement: .init(claimID: UUID(), admissionDeadline: deadline,
                              transactionHash: Data(repeating: 1, count: 32), outcome: .accepted),
            protectedAtUptime: 1
        )
        let encoder = PropertyListEncoder()
        let fields = [
            ("recoveredReceipt", try encoder.encode(retention)),
            ("pendingEthereumSettlement", try encoder.encode(settlement)),
        ]
        for (key, data) in fields {
            let value = try PropertyListSerialization.propertyList(from: data, format: nil)
            for profile in [pending, claimed, prepared] {
                try await assertInvalidField(key, value: value, in: profile)
            }
        }
    }

    @MainActor
    private func assertInvalidField(
        _ key: String, value: Any, in profile: Data, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try profile.write(to: defaultProfileURL, options: .atomic)
        try mutateFirstStoredRecord { $0[key] = value }
        let malformed = try Data(contentsOf: defaultProfileURL)
        XCTAssertThrowsError(try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: malformed),
                             "Unexpectedly decoded \(key)", file: file, line: line)
        try await assertStoredProfileUnavailableAndUnchanged(file: file, line: line)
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
}

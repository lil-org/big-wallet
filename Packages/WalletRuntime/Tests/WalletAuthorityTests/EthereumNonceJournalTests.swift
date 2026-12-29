import Foundation
import XCTest
@testable import WalletAuthority
import WalletDomain

final class EthereumNonceJournalTests: XCTestCase {
    private let claimID = UUID(uuidString: "123e4567-e89b-12d3-a456-426614174000")!
    private let token = RequestToken(value: UUID(uuidString: "123e4567-e89b-12d3-a456-426614174001")!)
    private let deadline = Date(timeIntervalSince1970: 1_800_000_000)
    private let transactionHash = Data(repeating: 0xab, count: 32)

    func testLateUncertaintyCannotReplaceFinalOutcomeOrRestartReceiptRetention() throws {
        let response = ResponseToExtension(recoveredEthereumTransaction: 1, payload: .error(.init(message: "Rejected", code: -32_000)))
        let data = try XCTUnwrap(ExtensionResponseEncoder(messages: .testingEnglish).exactResponseData(response))
        let accepted = settlement(.accepted)
        let rejected = settlement(.rejected(data, fullResponseDigest: nil))
        let uncertain = settlement(.uncertain, digest: Data(repeating: 1, count: 32))

        for (terminal, conflict) in [(accepted, rejected), (rejected, accepted)] {
            var entry = try broadcastingEntry()
            XCTAssertEqual(entry.activeLock, entry.lockIdentity)
            XCTAssertNil(entry.receiptRetention)
            XCTAssertTrue(entry.apply(uncertain, at: 10))
            XCTAssertEqual(entry.phase, .retained)
            XCTAssertNil(entry.activeLock)
            XCTAssertTrue(entry.apply(terminal, at: 20))
            XCTAssertEqual(entry.phase, terminal == accepted ? .accepted : .rejected)
            XCTAssertTrue(entry.isValid)
            XCTAssertEqual(entry.receiptRetention?.protectedAtUptime, 20)
            XCTAssertEqual(entry.unknownResponseDigest, uncertain.unknownResponseDigest)

            let settled = entry
            XCTAssertTrue(entry.apply(settlement(.uncertain, digest: Data(repeating: 2, count: 32)), at: 30))
            XCTAssertEqual(entry, settled)
            XCTAssertFalse(entry.apply(conflict, at: 40))
            XCTAssertEqual(entry, settled)
        }
    }

    func testSettlementMustMatchClaimHashAndAdmissionDeadline() throws {
        let original = try broadcastingEntry()
        var entry = original
        let mismatches: [EthereumNonceJournal.Settlement] = [
            .init(claimID: token.value, admissionDeadline: deadline, transactionHash: transactionHash, outcome: .accepted),
            .init(claimID: claimID, admissionDeadline: deadline, transactionHash: Data(count: 32), outcome: .accepted),
            .init(claimID: claimID, admissionDeadline: deadline.addingTimeInterval(1), transactionHash: transactionHash, outcome: .accepted),
        ]
        for mismatch in mismatches {
            XCTAssertFalse(entry.apply(mismatch, at: 10))
            XCTAssertEqual(entry, original)
        }
    }

    func testReservationsRequireUniqueOwnersAndUniqueAttemptsWithinEachProfile() throws {
        let first = try broadcastingEntry()
        var index = EthereumNonceJournal.Index(epoch: claimID)
        index.reservations = [first, try broadcastingEntry(profile: token.value)]
        XCTAssertTrue(index.hasValidReservations)
        index.reservations = [first, try broadcastingEntry(requestID: 2)]
        XCTAssertFalse(index.hasValidReservations)
        index.reservations = [first, try broadcastingEntry(attempt: String(repeating: "b", count: 32))]
        XCTAssertFalse(index.hasValidReservations)
    }

    func testLiveBroadcastBlocksBothReplacementModesEvenBeyondTheHorizon() throws {
        let entry = try broadcastingEntry()
        let candidate = try replacement(at: entry.protectedAtUptime + EthereumNonceJournal.reservationHorizon + 1)
        for automatic in [false, true] {
            XCTAssertTrue(entry.conflicts(with: candidate, automatic: automatic) {
                XCTFail("A broadcast already blocks replacement without reading the owner lock")
                return false
            })
        }
    }

    func testOnlyAutomaticReplacementMustWaitForTheHorizonAfterOwnerRelease() throws {
        for outcome in [EthereumNonceJournal.Settlement.Outcome.accepted, .uncertain] {
            var entry = try broadcastingEntry()
            XCTAssertTrue(entry.apply(settlement(outcome), at: 10))
            let horizon = entry.protectedAtUptime + EthereumNonceJournal.reservationHorizon
            let early = try replacement(at: horizon - 1)
            XCTAssertTrue(entry.conflicts(with: early, automatic: true) {
                XCTFail("The automatic nonce hold applies without reading the owner lock")
                return false
            })
            XCTAssertFalse(entry.conflicts(with: early, automatic: false) { false })
            XCTAssertTrue(entry.conflicts(with: early, automatic: false) { true })

            let eligible = try replacement(at: horizon)
            for automatic in [false, true] {
                XCTAssertFalse(entry.conflicts(with: eligible, automatic: automatic) { false })
                XCTAssertTrue(entry.conflicts(with: eligible, automatic: automatic) { true })
            }
        }
    }

    func testReceiptRequiresBothClocksToExpireAfterRestart() {
        var retention = EthereumNonceJournal.ReceiptRetention(admissionDeadline: deadline, protectedAtUptime: 100)
        let lifetime = ExtensionBridge.responseExpiry
        let expiry = deadline.addingTimeInterval(lifetime)
        XCTAssertFalse(retention.isExpired(at: expiry, uptime: { 0 }))
        XCTAssertEqual(retention.protectedAtUptime, 0)
        XCTAssertFalse(retention.isExpired(at: expiry.addingTimeInterval(-1), uptime: { lifetime }))
        XCTAssertTrue(retention.isExpired(at: expiry, uptime: { lifetime }))
    }

    private func settlement(_ outcome: EthereumNonceJournal.Settlement.Outcome, digest: Data? = nil) -> EthereumNonceJournal.Settlement {
        .init(claimID: claimID, admissionDeadline: deadline, transactionHash: transactionHash, outcome: outcome, unknownResponseDigest: digest)
    }

    private func replacement(at uptime: TimeInterval) throws -> EthereumNonceJournal.Entry {
        var candidate = try broadcastingEntry(profile: token.value)
        candidate.phase = .reserved
        candidate.transactionHash = nil
        candidate.protectedAtUptime = uptime
        return candidate
    }

    private func broadcastingEntry(requestID: Int = 1, profile: UUID? = nil,
                                   attempt: String = String(repeating: "a", count: 32)) throws -> EthereumNonceJournal.Entry {
        let fields: [String: Any] = ["device": 1, "inode": 1, "processID": 42, "processInstance": token.rawValue]
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let identity = try PropertyListDecoder().decode(ExtensionRequestStoreFiles.NonceLockIdentity.self, from: data)
        return .init(
            key: .init(chainID: 1, address: Data(count: 20), nonce: Data(count: 32)),
            requestID: requestID, token: token, profileIdentifier: profile, claimID: claimID, enqueueAttempt: attempt,
            requestFingerprint: Data(count: 32), responseOwnerDigest: Data(count: 32), lockIdentity: identity,
            admissionDeadline: deadline, phase: .broadcasting, transactionHash: transactionHash, protectedAtUptime: 5
        )
    }
}

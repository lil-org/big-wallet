import CryptoKit
import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestReceiptRecoveryTests: StoredRequestTestCase {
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

            let deadline = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
            let expiryUptime = uptime.value + ExtensionBridge.responseExpiry
            func poll() async -> ExtensionBridge.ResponseReadResult {
                await pollerForMissingTransfer(bridge).poll(handle: handle, configurationKey: fixture.request.configurationKey,
                    maintenance: .interactive, document: document)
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
        failWrites.value = true
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("A live broadcaster can still settle the request") }
        execution.releaseLease()
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_718))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: foreign)
        else { return XCTFail("Only the originating document can recover the hash") }
        for mode in [ResponseMaintenance.none, .interactive] {
            switch await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document) {
            case .journalReceipt(let receipt): XCTAssertEqual(receipt.json as NSDictionary, expected)
            case .response(let delivery): XCTAssertEqual(delivery.response.json as NSDictionary, expected)
            default: return XCTFail("A failed retention write must still deliver the verified hash")
            }
        }
        XCTAssertGreaterThan(failures.value, 0)
        failSync.value = true
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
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
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("A live owner can still finish checkpointing") }
        execution.releaseLease()
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_705))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: foreign)
        else { return XCTFail("Only the originating document may recover this checkpoint") }
        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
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
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("The live owner may still publish the RPC result") }
        execution.releaseLease()
        let healthy = maintenancePoller()
        for profile in [claimed, pending] {
            try profile.write(to: defaultProfileURL, options: .atomic)
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
                else { return XCTFail("The originating document should recover the journal's broadcast hash") }
                XCTAssertEqual(receipt.json as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            }
            guard case .journalReceipt(let receipt) = await healthy.poll(handle: handle, configurationKey: key, maintenance: .none, document: document),
                  case .response(let delivery) = await healthy.poll(handle: handle, configurationKey: key, maintenance: .interactive, document: document)
            else { return XCTFail("Maintenance should persist the receipt that the document already observed") }
            XCTAssertEqual(delivery.response.json as NSDictionary, receipt.json as NSDictionary)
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
            await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: mode, document: document)
        }
        let expiry = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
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
            await healthyPoller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .interactive, document: document)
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
                  maintenance: .none, document: nextDocument) else { return XCTFail("A newer issuance with the same deadline must remain pending") }
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-120))
        try await assertUnknownReceiptAfterProfileRestore(execution: execution, document: document, checkpoint: checkpoint, pending: pending)
        try checkpoint.write(to: defaultProfileURL, options: .atomic)
        guard case .response(let recovered) = await interactivePoll() else { return XCTFail("The restored checkpoint should be recoverable before expiry") }
        XCTAssertEqual(recovered.response.json as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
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
    func testStoredTransferAfterRebootUsesJournalUntilReceiptExpiryThenOnlyPreventsReplay() async throws {
        let uptime = LockedTestValue<TimeInterval>(7_200)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_717)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        clock.setDate(clock.date.addingTimeInterval(50))
        uptime.value += 50
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let sender = StorageBroadcastSender()
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)
        let completed = await completeReviewedExecution(execution, result: result)
        XCTAssertEqual(completed, .persisted)
        let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)

        let expiry = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
        clock.setDate(expiry.addingTimeInterval(-1))
        uptime.value = 7_210
        bridge = makeNonceReservationBridge(uptime: uptime)
        let poller = maintenancePoller()
        func poll(_ mode: ResponseMaintenance) async -> ExtensionBridge.ResponseReadResult {
            await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
        }
        guard case .journalReceipt(let receipt) = await poll(.none) else {
            return XCTFail("The journal must outlive the stored response")
        }
        XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        clock.setDate(expiry)
        guard case .available(let queue) = await bridge.list(profileIdentifier: nil) else { throw Failure.expectedValue }
        XCTAssertTrue(queue.isEmpty)
        let recovery = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertTrue(recovery.isEmpty)
        let status = await bridge.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup)
        XCTAssertEqual(status, .missing)
        guard case .missing = await poll(.interactive), case .missing = await poll(.none) else {
            return XCTFail("An expired receipt must end polling even while the admission remains protected")
        }
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journal)).isEmpty)
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertFalse(replay.approvalRequired)
        XCTAssertEqual(sender.calls, 1)
    }

    func testRebootHidesExpiredEthereumRejectionWithoutJournalReceipt() async throws {
        let uptime = LockedTestValue<TimeInterval>(7_200)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_718)
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let result = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
        XCTAssertEqual(result, .persisted)
        let start = clock.date
        clock.setDate(start.addingTimeInterval(ExtensionBridge.responseExpiry))
        uptime.value = 20
        let store = removalStore()
        let key = fixture.request.configurationKey
        XCTAssertTrue(try recoveryRequests(store.listRecoveryRequests(profileIdentifier: nil)).isEmpty)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup), .missing)
        guard case .missing = await maintenancePoller(store).poll(handle: handle, configurationKey: key,
                                                                 maintenance: .none, document: document) else {
            return XCTFail("A rejection before broadcast has no journal receipt to wait for")
        }
        clock.setDate(start)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup), .ready)
    }

    @MainActor
    func testRebootHidesExpiredRecoveredReceiptWhileItsAdmissionStillPreventsReplay() async throws {
        try await checkRecoveredReceiptAfterReboot(recoveredBeforeReboot: true)
    }

    @MainActor
    func testExpiredCheckpointFirstRecoveredAfterRebootDoesNotOccupyTheQueue() async throws {
        try await checkRecoveredReceiptAfterReboot(recoveredBeforeReboot: false)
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
                await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: mode, document: document)
            }
            func checkReceipt() async {
                switch await poll(.interactive) {
                case .response(let delivery): XCTAssertEqual(delivery.response.json as NSDictionary, expected as NSDictionary)
                case .journalReceipt(let receipt): XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
                default: XCTFail("Both clocks are required to retire the receipt")
                }
            }
            let expiry = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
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
    func testReadableCheckpointDeliversJournalReceiptWhileRevocationLedgerIsUnavailable() async throws {
        let fixture = try makeTransactionFixture(id: 77_679)
        let key = fixture.request.configurationKey
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim, automaticNonce: "0x0")
        let prepared = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(prepared, .persisted)
        let checkpoint = try Data(contentsOf: defaultProfileURL)
        let (writer, poller) = unavailableLedgerPoller()
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("An in-flight broadcast has no receipt yet") }
        let broadcast = try XCTUnwrap(execution.broadcast)
        let sender = StorageBroadcastSender()
        let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: sender)
        let result = try XCTUnwrap(sent)
        guard case .retry = writer.execution.attemptCompletion(permit: execution.permit, result: result) else { throw Failure.expectedValue }
        let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
            else { return XCTFail("The journal contains the original document's verified receipt") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        }
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 77_678))
        guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: foreign),
              case .missing = await poller.poll(handle: handle, configurationKey: "https://other.example", maintenance: .none, document: document),
              case .pending = writer.delivery.responseStatus(handle: handle, configurationKey: key, access: .worker),
              case .missing = writer.delivery.recoverMissingEthereumResponse(handle: handle, configurationKey: key, access: .worker)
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
                    maintenance: mode, document: document) else { return XCTFail("Expected the original document's stored response") }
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
                                               maintenance: .none, document: document)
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
            guard case .retry = writer.execution.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("Expected a retry without the lock") }
            XCTAssertEqual(journalReads.value, 0)
            try files.moveItem(at: savedLock, to: lock)
            guard case .retry = writer.execution.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("Expected a retry with an unreadable journal") }
            XCTAssertGreaterThan(journalReads.value, 0)
            damagedJournal.value = false
            guard case .retry = writer.execution.attemptCompletion(permit: execution.permit, result: result) else { return XCTFail("The profile is still unavailable") }
            let rows = try nonceReservations(in: Data(contentsOf: journal))
            XCTAssertEqual(rows.first { $0["requestID"] as? Int == id }?["phase"] as? String, linked ? "rejected" : "accepted")
            XCTAssertEqual(rows.first { $0["requestID"] as? Int == other.id }?["phase"] as? String, "broadcasting")
            let expected = try XCTUnwrap(result.response(for: execution.permit)).json(messages: .testingEnglish)
            guard case .document(let document) = fixture.ingress.responseOwner,
                  case .journalReceipt(let receipt) = await pollerForMissingTransfer(ExtensionBridge(store: writer)).poll(
                    handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .interactive, document: document)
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
            guard case .finished(.persisted) = writer.execution.attemptCompletion(permit: execution.permit, result: result) else {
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
    func testProfileOnlyRejectionSurvivesBytePressureAndExpiryUntilTheNonceJournalRecovers() async throws {
        useSimulatedUptime()
        let (fixture, handle, writer) = try await rejectWithUnavailableNonceJournal(id: 77_790)
        bridge = writer
        let retained = try await fillCompletedByteCapacity(startingID: 78_000, host: fixture.request.host)
        let oldest = try XCTUnwrap(retained.first)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew))
        _ = try accepted(await bridge.enqueue(ingress: makeFixture(id: 77_792, host: fixture.request.host).ingress, profileIdentifier: nil))
        guard case .missing = await bridge.load(handle: oldest.handle),
              case .found = await bridge.load(handle: handle) else {
            return XCTFail("Admission must evict an ordinary response before the outstanding settlement")
        }
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry + 1))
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
        let horizon = EthereumNonceJournal.reservationHorizon
        uptime.value += horizon
        clock.setDate(clock.date.addingTimeInterval(horizon))
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertTrue(try nonceReservations(in: Data(contentsOf: journal)).isEmpty)

        _ = try accepted(await bridge.enqueue(ingress: makeFixture(id: 77_795, host: fixture.request.host).ingress, profileIdentifier: nil))
        guard case .missing = await bridge.load(handle: oldest.handle) else { return XCTFail("Expected capacity eviction") }
        let delivery = try await deliveredAuthority(handle)
        let error = try XCTUnwrap(delivery.response["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, "insufficient funds")

        let expiry = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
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
    private func checkRecoveredReceiptAfterReboot(recoveredBeforeReboot: Bool) async throws {
        let uptime = LockedTestValue<TimeInterval>(7_200)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 77_715)
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        clock.setDate(clock.date.addingTimeInterval(50))
        uptime.value += 50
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
        try checkpoint.write(to: defaultProfileURL, options: .atomic)
        if recoveredBeforeReboot {
            let before = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
            XCTAssertEqual(before.map(\.handle), [handle])
            XCTAssertEqual(before.map(\.phase), [.responded])
            let unavailable = makeBridge(clock: { [clock = clock!] in clock.date },
                                         systemUptime: { .nan }, continuousTime: { uptime.value })
            guard case .unavailable = await unavailable.list(profileIdentifier: nil),
                  case .partial(let deferred, _) = await unavailable.listRecoveryRequests(profileIdentifier: nil) else {
                return XCTFail("Unknown receipt expiry must defer notification")
            }
            XCTAssertTrue(deferred.isEmpty)
            let results = await unavailable.applyCompletedResponses([
                .init(id: handle.id, configurationKey: key, token: handle.token),
                .init(id: handle.id, configurationKey: key, token: .init(value: UUID()))
            ], profileIdentifier: nil)
            XCTAssertEqual(results, [.unavailable, .missing])
        }

        let expiry = EthereumNonceJournal.responseRecoveryDeadline(fixture.request.admissionDeadline)
        clock.setDate(expiry)
        uptime.value = 7_210
        bridge = makeNonceReservationBridge(uptime: uptime)
        guard case .available(let empty) = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("The expired receipt must leave the popup available")
        }
        XCTAssertTrue(empty.isEmpty)
        let idle = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertTrue(idle.isEmpty)
        let other = try makeConnectionFixture(id: 77_716, provider: .ethereum, host: "pending.example")
        let pending = try accepted(await bridge.enqueue(ingress: other.ingress, profileIdentifier: nil)).handle
        let status = await bridge.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup)
        XCTAssertEqual(status, .missing)
        let results = await bridge.applyCompletedResponses([
            .init(id: handle.id, configurationKey: key, token: handle.token),
            .init(id: pending.id, configurationKey: other.request.configurationKey, token: pending.token)
        ], profileIdentifier: nil)
        XCTAssertEqual(results, [.missing, .pending])
        guard case .available(let queue) = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("An expired receipt must leave the popup queue available")
        }
        XCTAssertEqual(Array(queue.keys), [pending])
        let recovery = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(recovery.map(\.handle), [pending])
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertFalse(replay.approvalRequired)
        XCTAssertEqual(sender.calls, 1)

        clock.setDate(expiry.addingTimeInterval(-1))
        let restored = try recoveryRequests(await bridge.listRecoveryRequests(profileIdentifier: nil))
        XCTAssertEqual(Set(restored.map(\.handle)), [pending, handle])
        let available = await bridge.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup)
        XCTAssertEqual(available, .ready)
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
}

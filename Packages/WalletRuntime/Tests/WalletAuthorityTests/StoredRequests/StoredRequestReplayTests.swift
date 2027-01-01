import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestReplayTests: StoredRequestTestCase {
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
        let entry = try XCTUnwrap(snapshots[first.handle])
        guard case .found(let loaded) = await bridge.load(handle: entry.handle) else { throw Failure.expectedValue }
        XCTAssertEqual(loaded.nativeDeliveryNonce, first.nativeDeliveryNonce)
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
        let raw = fixture.ingress.canonicalPayload.json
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

        uptime.value += EthereumNonceJournal.reservationHorizon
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
            await bridge.prepareResponseDelivery(handle: handle, configurationKey: fixture.request.configurationKey, document: document)
        }
        let beforeAdmission = try Data(contentsOf: defaultProfileURL)
        let first = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let firstPending = try Data(contentsOf: defaultProfileURL)
        let firstClaim = try approvalClaim(await bridge.claim(handle: first))
        let firstExecution = try await reviewedExecution(firstClaim, automaticNonce: "0x0")

        let document = NativeRequestContext.DocumentIdentity(tabID: 2, frameID: 0, documentID: nil, documentSession: attempt(for: 78_821))
        let raw = fixture.ingress.canonicalPayload.json
        guard case .accepted(let retry) = ExtensionBridge.dappIngressResult(request: fixture.request, rawObject: raw, responseOwner: .document(document))
        else { throw Failure.expectedValue }
        try beforeAdmission.write(to: defaultProfileURL, options: .atomic)
        guard case .unavailable = await bridge.enqueue(ingress: retry, profileIdentifier: nil) else {
            return XCTFail("A live reservation already owns this attempt")
        }
        let poller = pollerForMissingTransfer(bridge)
        let key = fixture.request.configurationKey
        guard case .pending = await poller.poll(handle: first, configurationKey: key, maintenance: .none, document: firstDocument)
        else { return XCTFail("Polling must wait for the live owner") }
        firstExecution.releaseLease()
        guard case .missing = await poller.poll(handle: first, configurationKey: key, maintenance: .interactive, document: firstDocument)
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
        XCTAssertEqual(firstDelivery.response.json as NSDictionary, unknown.json(messages: .testingEnglish) as NSDictionary)

        try terminal.write(to: defaultProfileURL, options: .atomic)
        guard case .missing = await delivery(second, to: firstDocument),
              case .response(let secondDelivery) = await delivery(second, to: document) else {
            return XCTFail("Only the document owning the checkpoint can receive its RPC result")
        }
        let expected = try XCTUnwrap(result.response(for: secondExecution.permit))
        XCTAssertEqual(secondDelivery.response.json as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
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

        let horizon = EthereumNonceJournal.reservationHorizon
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
        let raw = fixture.ingress.canonicalPayload.json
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
        uptime.value += EthereumNonceJournal.reservationHorizon + 1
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
        uptime.value += EthereumNonceJournal.reservationHorizon - 1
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
        var raw = replay.ingress.canonicalPayload.json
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
                handle: original.handle, configurationKey: fixture.request.configurationKey, document: owner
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
        guard case .response(let delivery) = await bridge.prepareResponseDelivery(
            handle: recovered.handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Expected the stored result") }
        XCTAssertEqual(delivery.response["result"] as? String, "signed")
    }

    func testExpiryByHandleClosesAnUncommittedClaimAfterAbandonment() async throws {
        let fixture = try makeTransactionFixture(id: 780)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        guard case .unavailable = await bridge.pollResponse(handle: handle, configurationKey: fixture.request.configurationKey,
            maintenance: .expire, document: testDocumentIdentity) else {
            return XCTFail("A live claim must finish releasing its lock")
        }
        let released = await bridge.abandon(claim: claim)
        XCTAssertEqual(released, .persisted)
        guard case .responded = await bridge.claim(handle: handle) else { return XCTFail("An expired claim reopened") }
        let response = try responseJSON(await bridge.pollResponse(handle: handle, configurationKey: fixture.request.configurationKey,
            maintenance: .expire, document: testDocumentIdentity))
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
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
        guard case .pending = await bridge.pollResponse(handle: original.handle, configurationKey: fixture.request.configurationKey,
            maintenance: .expire, document: testDocumentIdentity) else {
            return XCTFail("Expiry must leave a committed broadcast running")
        }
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
            handle: recovered.handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(
            (response["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
    }

    func testReplayOnlyFlagRequiresABoolean() throws {
        let fixture = try makeFixture(id: 2)
        var object = fixture.ingress.canonicalPayload.json
        for value: Any in [0, 1, "true", NSNull()] {
            object["replayOnly"] = value
            guard case .invalid = ExtensionBridge.dappIngressResult(
                request: fixture.request,
                rawObject: object, responseOwner: testDocumentResponseOwner
            ) else { return XCTFail("Expected malformed recovery flag rejection") }
        }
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
}

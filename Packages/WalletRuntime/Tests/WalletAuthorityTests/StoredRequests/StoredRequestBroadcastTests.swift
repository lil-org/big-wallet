import CryptoKit
import Darwin
import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestBroadcastTests: StoredRequestTestCase {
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
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("The checkpoint owner can still send the transaction") }
        permit?.releaseLease()
        permit = nil
        claim = nil
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key,
                maintenance: mode, document: document) else { return XCTFail("Expected the abandoned checkpoint's unknown status") }
            XCTAssertEqual(receipt.json as NSDictionary, recovery as NSDictionary)
        }

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let delivered = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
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
            maintenance: .none, document: document) else { return XCTFail("Expected the journal's unknown outcome after owner exit") }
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
            guard case .finished(.ownershipLost) = removalStore().execution.attemptCompletion(permit: execution.permit, result: result) else {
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
            for mode in [ResponseMaintenance.none, .interactive] {
                guard case .response(let delivery) = await poller.poll(handle: handle, configurationKey: key,
                    maintenance: mode, document: document) else {
                    return XCTFail("The acknowledged transfer must deliver its saved outcome after restart")
                }
                XCTAssertEqual(delivery.response.json as NSDictionary, expected as NSDictionary)
            }
            let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
                documentID: document.documentID, documentSession: attempt(for: 77_699))
            let wrongToken = RequestHandle(id: handle.id, token: .init(value: UUID()), profileIdentifier: profileID)
            let wrongProfile = RequestHandle(id: handle.id, token: handle.token, profileIdentifier: UUID())
            for (candidate, origin, reader) in [(wrongToken, key, document), (wrongProfile, key, document),
                                                (handle, "https://other.example", document), (handle, key, foreign)] {
                guard case .missing = await poller.poll(handle: candidate, configurationKey: origin, maintenance: .interactive, document: reader)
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
                    maintenance: mode, document: document) else { return XCTFail("Expected the verified journal receipt") }
                XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
            }
            for role in [NativeRequestContext.ResponseAccess.worker, .popup] {
                guard case .unavailable = await bridge.authorizeResponseAccess(handle: handle, configurationKey: key, access: role),
                      case .missing = await bridge.recoverMissingEthereumResponse(handle: handle, configurationKey: key, access: role)
                else { return XCTFail("Background roles cannot recover journal results from a corrupt profile") }
            }
            for (origin, reader) in [(key, foreign), ("https://other.example", document)] {
                guard case .unavailable = await poller.poll(handle: handle, configurationKey: origin, maintenance: .interactive, document: reader)
                else { return XCTFail("Only the originating document can recover the receipt") }
            }
            XCTAssertEqual(try Data(contentsOf: url), corrupt)
            try FileManager.default.removeItem(at: url)
            if !rejected {
                let lock = rootURL.appendingPathComponent("bridge-v9.lock")
                try FileManager.default.removeItem(at: directory)
                try FileManager.default.removeItem(at: lock)
                for mode in [ResponseMaintenance.none, .interactive] {
                    guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
                    else { return XCTFail("A surviving journal must keep the document polling until the store lock returns") }
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
                await bridge.performMaintenance(profileIdentifier: profileID)
            }
            guard case .response(let recovered) = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, document: document),
                  case .snapshot(let fresh) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: profileID) else {
                return XCTFail("Journal delivery must survive loss of the entire profile file")
            }
            XCTAssertNotEqual(fresh.version.context, fixture.ingress.authority.context)
            var expectedState = fresh.json
            XCTAssertNotNil(expectedState.removeValue(forKey: "ethereumNonceEpoch"))
            XCTAssertEqual(recovered.state.json as NSDictionary, expectedState as NSDictionary)
            XCTAssertEqual(recovered.response.json as NSDictionary, expected as NSDictionary)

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
        guard case .retry = writer.execution.attemptCompletion(permit: execution.permit, result: result) else {
            return XCTFail("Keep the definitive RPC result while its checkpoint is inaccessible")
        }
        let poller = pollerForMissingTransfer(bridge)
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
            maintenance: .none, document: document) else { return XCTFail("The live broadcaster still owns this transfer") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.path))
        guard case .available(let requests, _) = await bridge.listRecoveryRequests(profileIdentifier: nil), requests.isEmpty else {
            return XCTFail("Recovery should find an empty replacement store")
        }
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .unavailable = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey,
                maintenance: mode, document: document) else { return XCTFail("Keep polling while the original broadcast is live") }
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
        guard case .finished(.retryablePersistenceFailure) = writer.execution.attemptCompletion(permit: execution.permit, result: result)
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
                    maintenance: mode, document: document) else { return XCTFail("Expected a verified unknown status") }
                XCTAssertEqual(receipt.json as NSDictionary, canonical as NSDictionary)
            }
        }
        XCTAssertEqual(sender.calls, 1)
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
                guard case .retry = store.execution.attemptCompletion(permit: execution.permit, result: result) else {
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
            guard case .finished(.retryablePersistenceFailure) = failing.execution.attemptCompletion(permit: execution.permit, result: result)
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
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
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
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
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
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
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
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
            ) else { return XCTFail("Expected durable response delivery") }
            let wire = try WireProtocol.Replies.NativeDelivery.delivery(
                response: envelope.response, state: XCTUnwrap(WireProtocol.JSONObject(envelope.state.json))
            ).encode(id: handle.id)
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
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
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
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.internalErrorCode)
        XCTAssertNil((delivered["error"] as? [String: Any])?["data"])
    }
}

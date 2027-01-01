import CryptoKit
import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNonceRecoveryTests: StoredRequestTestCase {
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

        let horizon = EthereumNonceJournal.reservationHorizon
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
            guard case .finished(.persisted) = writer.execution.attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("The checkpoint owner must publish its RPC result while the index is unavailable")
            }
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
              case .partial(let recoverable, _) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("The unrelated request must remain visible during recovery")
        }
        XCTAssertEqual(deferred, [handle])
        XCTAssertEqual(Set(snapshots.keys), [other])
        XCTAssertEqual(recoverable.map(\.handle), [other])
        let otherRejection = await bridge.reject(handle: other)
        XCTAssertEqual(otherRejection, .persisted)
        guard case .partial(let completedRequests, _) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("The completed request must be recoverable while the transaction is deferred")
        }
        XCTAssertEqual(completedRequests.map(\.handle), [other])
        XCTAssertEqual(completedRequests.map(\.phase), [.responded])
        let acknowledged = await bridge.acknowledgeResponse(handle: other, configurationKey: unrelated.request.configurationKey, access: .worker)
        XCTAssertEqual(acknowledged, .persisted)
        guard case .partial(let remaining, _) = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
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
            guard case .finished(.persisted) = store.execution.attemptCompletion(permit: execution.permit, result: result) else {
                return XCTFail("The response must remain publishable during nonce quarantine")
            }
            let delivery = try await deliveredAuthority(handle)
            XCTAssertEqual(delivery.response as NSDictionary, expected as NSDictionary)
            let reuse = try await authorizeAutomaticNonce("0x0", id: id + 1)
            XCTAssertEqual(reuse, .retryablePersistenceFailure)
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
            let observation = try observer.withRequiredLock { try XCTUnwrap(observer.nonceStorage).observeLocked() }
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
            uptime.value += EthereumNonceJournal.reservationHorizon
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
    func testCorruptEthereumNonceIndexWithOldModificationDateStartsFullUptimeQuarantine() async throws {
        let uptime = LockedTestValue<TimeInterval>(1)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let horizon = EthereumNonceJournal.reservationHorizon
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
            uptime.value += EthereumNonceJournal.reservationHorizon + 1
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
            let live = await poller.poll(handle: handle, configurationKey: fixture.request.configurationKey, maintenance: .none, document: document)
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
}

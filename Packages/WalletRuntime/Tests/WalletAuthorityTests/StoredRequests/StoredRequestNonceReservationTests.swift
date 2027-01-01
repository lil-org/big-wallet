import CryptoKit
import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNonceReservationTests: StoredRequestTestCase {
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
                              maintenance: .none, document: document)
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
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
            )
        }
        guard case .pending = await delivery() else { return XCTFail("The first observation saw a live owner") }
        guard case .unavailable = await delivery() else { return XCTFail("The orphan needs readable nonce evidence") }
        let delivered = try await deliveredAuthority(handle)
        XCTAssertEqual(delivered.response as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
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
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, document: owner)
        else { return XCTFail("A live broadcaster can still publish a definitive result") }
        execution.releaseLease()
        guard case .response(let delivery) = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: owner)
        else { return XCTFail("The orphaned checkpoint must identify the possibly submitted transaction") }
        XCTAssertEqual(delivery.response.json as NSDictionary, expected as NSDictionary)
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

        let horizon = EthereumNonceJournal.reservationHorizon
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
        uptime.value += EthereumNonceJournal.reservationHorizon + 1
        clock.setDate(clock.date.addingTimeInterval(EthereumNonceJournal.reservationHorizon + 1))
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
        let poller = pollerForMissingTransfer(bridge)
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("A live broadcaster can still settle") }
        execution.releaseLease()
        let expected = execution.recoveryResponse.json(messages: .testingEnglish)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .journalReceipt(let receipt) = await poller.poll(handle: handle, configurationKey: key, maintenance: mode, document: document)
            else { return XCTFail("The original document should receive the journal's broadcast hash") }
            XCTAssertEqual(receipt.json as NSDictionary, expected as NSDictionary)
        }
        let foreign = NativeRequestContext.DocumentIdentity(tabID: document.tabID, frameID: document.frameID,
            documentID: document.documentID, documentSession: attempt(for: 78_836))
        guard case .unavailable = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: foreign)
        else { return XCTFail("A different document cannot recover this receipt") }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), corrupt)
    }

    @MainActor
    func testMissingAdmissionPollStartsNonceHoldOnceAfterBroadcasterExits() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let horizon = EthereumNonceJournal.reservationHorizon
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
        let poller = pollerForMissingTransfer(bridge)
        uptime.value += horizon + 1
        guard case .pending = await poller.poll(handle: handle, configurationKey: key, maintenance: .interactive, document: document)
        else { return XCTFail("The live broadcaster still owns the nonce") }
        execution.releaseLease()
        guard case .missing = await poller.poll(handle: handle, configurationKey: "https://other.example", maintenance: .none, document: document)
        else { return XCTFail("Another origin cannot observe the broadcast") }
        XCTAssertEqual(try Data(contentsOf: journal), broadcasting)
        guard case .response(let first) = await poller.poll(handle: handle, configurationKey: key, maintenance: .none, document: document)
        else { return XCTFail("The original document must recover the broadcast outcome") }
        XCTAssertEqual(first.response.json as NSDictionary, execution.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)

        uptime.value += horizon - 1
        bridge = makeNonceReservationBridge(uptime: uptime)
        let restarted = pollerForMissingTransfer(bridge)
        guard case .response(let repeated) = await restarted.poll(handle: handle, configurationKey: key, maintenance: .interactive, document: document)
        else { return XCTFail("The document must still recover its response after restart") }
        XCTAssertEqual(repeated.response.json as NSDictionary, first.response.json as NSDictionary)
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
        let horizon = EthereumNonceJournal.reservationHorizon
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
}

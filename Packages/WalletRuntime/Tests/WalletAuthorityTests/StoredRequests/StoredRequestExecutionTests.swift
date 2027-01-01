import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestExecutionTests: StoredRequestTestCase {
    @MainActor
    func testEthereumAuthorizationExpiresAtPreflightDeadlineForPopupAndNativeReviews() async throws {
        let clock = try XCTUnwrap(self.clock)
        let writer = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: .init(messages: .testingEnglish, clock: { clock.date }, monotonicClock: { clock.instant }))
        for native in [false, true] {
            let fixture = try makeTransactionFixture(id: native ? 77_087 : 77_086)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, preflightDeadline: clock.instant)
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    throw Failure.expectedValue
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision)).get()
            XCTAssertTrue(approval.preflightIsCurrent(at: clock.instant.advanced(by: .nanoseconds(-1))))
            XCTAssertEqual(writer.execution.authorize(claim: claim, approval: approval), .preflightExpired)
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .persisted)
        }
    }

    @MainActor
    func testPreflightExpiringDuringNonceReservationRequiresFreshReview() async throws {
        let clock = try XCTUnwrap(self.clock)
        let fixture = try makeTransactionFixture(id: 77_080)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
            manualNonce: "0x2", preflightDeadline: clock.instant + .seconds(1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision)).get()
        let sidecar = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let writer = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(
            messages: .testingEnglish, clock: { clock.date }, monotonicClock: { clock.instant },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let base = io
                io.replace = { data, url in
                    try base.replace(data, url)
                    if url == sidecar { clock.advanceUptime(by: 1_000_000_000) }
                }
            }))
        XCTAssertEqual(writer.execution.authorize(claim: claim, approval: approval), .preflightExpired)
        XCTAssertEqual(writer.execution.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true), .persisted)
        guard case .found(let fresh) = writer.execution.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(fresh.phase, .queued)
        XCTAssertEqual(fresh.requestBinding?.replacementNonce?.nonce, "0x2")
        XCTAssertFalse(consent.authorizationIsAvailable)
    }

    @MainActor
    func testExpiryDuringPrivateKeyValidationStopsSigningAndPreservesNativeReview() async throws {
        let clock = try XCTUnwrap(self.clock)
        let fixture = try makeTransactionFixture(id: 77_081)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
            manualNonce: "0x7", preflightDeadline: clock.instant + .seconds(1))
        let writer = ExtensionBridge(store: ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: .init(messages: .testingEnglish, clock: { clock.date }, monotonicClock: { clock.instant })))
        let processor = StorageExecutionProcessor(broadcasts: true)
        let sender = StorageBroadcastSender()
        let key = try XCTUnwrap(WalletPrivateKey(data: Data(repeating: 1, count: 32)))
        defer { key.invalidate() }
        let catalog = reviewCatalogForTesting(action: consent.intent.action)
        let finalizer = NativeApprovalFinalizer(store: writer, executionEnvironment: .init(
            requestProcessor: processor, broadcaster: sender, clock: { clock.date }),
            refreshWalletCatalog: { catalog },
            makeSigningPreparation: { scope in
                makeWalletSigningPreparationForTesting(scope: scope, sign: { operation, _ in
                    operation.sign(with: key, validatingSource: { clock.advanceUptime(by: 1_000_000_000); return true })
                }, commit: .native, clock: { clock.date })
            },
            networkResolver: { AuthorityTestNetworks.resolver.approvalResolution(chainId: $0) },
            customDefinitionResult: { _ in .unavailable })
        let result = await finalizer.attempt(consent: consent)
        XCTAssertEqual(result, .preflightExpired)
        XCTAssertEqual(processor.calls, 1)
        XCTAssertEqual(sender.calls, 0)
        guard case .found(let restored) = await writer.load(handle: handle),
              case .queued(_, .delivered) = restored.state else { throw Failure.expectedValue }
        XCTAssertEqual(restored.nativeDeliveryReceipt, snapshot.nativeDeliveryReceipt)
        XCTAssertEqual(restored.requestBinding?.replacementNonce?.nonce, "0x7")
        XCTAssertFalse(consent.authorizationIsAvailable)
    }

    @MainActor
    func testAuthorizationRechecksDeadlineAfterProfileRead() async throws {
        let callbackClock = clock!
        let fixture = try makeTransactionFixture(id: 76_050)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try reviewedApproval(claim)
        clock.setDate(claim.executionDeadline.addingTimeInterval(-0.01))
        let reads = LockedTestValue(0)
        let expectedProfileURL = profileURL(handle.profileIdentifier)
        let authorizer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
            let result = baseIO.readSnapshot(url, maximumBytes)
            if url == expectedProfileURL {
                reads.withValue { $0 += 1 }
                callbackClock.setDate(claim.executionDeadline)
            }
            return result
        }
            })
        let authorized = await authorizer.authorize(claim: claim, approval: approval)
        XCTAssertGreaterThan(reads.value, 0)
        XCTAssertEqual(authorized, .ownershipLost)
        claim.releaseUnapproved()
        guard case .found(let recovered) = await bridge.load(handle: handle) else {
            return XCTFail("Expected expired request recovery")
        }
        XCTAssertEqual(recovered.phase, .queued)
    }

    @MainActor
    func testSigningAndPublicationRecheckDeadlineAfterProfileRead() async throws {
        for (index, boundary) in ["signing", "broadcast", "completion"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_052 + index, host: "read-deadline-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let approval = try reviewedApproval(claim)
            let deadline = claim.executionDeadline
            let callbackClock = clock!
            let expireDuringRead = LockedTestValue(false)
            let reads = LockedTestValue(0)
            let expectedProfileURL = profileURL(handle.profileIdentifier)
            let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { callbackClock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
                    let result = baseIO.readSnapshot(url, maximumBytes)
                    if expireDuringRead.value, url == expectedProfileURL {
                        reads.withValue { $0 += 1 }
                        callbackClock.setDate(deadline)
                    }
                    return result
                }
            }
            ))
            guard claim.adoptForExecution(),
                  case .authorized(let permit) = store.execution.authorize(claim: claim, approval: approval),
                  permit.consumeExecution() else { return XCTFail("Expected approved execution") }
            defer { permit.releaseLease() }
            let broadcast: PreparedBroadcast?
            if boundary == "signing" {
                broadcast = nil
            } else {
                broadcast = try await preparedBroadcastForTesting(permit: permit, clock: { callbackClock.date })
            }
            clock.setDate(deadline.addingTimeInterval(-0.01))
            expireDuringRead.value = true
            switch boundary {
            case "signing":
                var entered = false
                let result = permit.withCurrentAuthority {
                    entered = true
                    return true
                }
                XCTAssertNil(result)
                XCTAssertFalse(entered)
            case "broadcast":
                let prepared = store.execution.prepareBroadcast(permit: permit, broadcast: try XCTUnwrap(broadcast))
                guard case .ownershipLost = prepared else { return XCTFail("Expired execution must not checkpoint") }
            default:
                let completion = try XCTUnwrap(broadcast?.recoveryCompletion(for: permit))
                XCTAssertEqual(store.completeWithoutNetworkContentionForTesting(permit: permit, result: completion), .ownershipLost)
            }
            XCTAssertGreaterThan(reads.value, 0, boundary)
        }
    }

    @MainActor
    func testDroppedPermitReleasesPhysicalLockDespiteRetainedClaimAliases() async throws {
        let fixture = try makeTransactionFixture(id: 76_060)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copiedClaim = claim
        XCTAssertTrue(claim.adoptForExecution())
        let approval = try reviewedApproval(claim)
        var permit: ExtensionBridge.ApprovedExecutionPermit?
        switch await bridge.authorize(claim: claim, approval: approval) {
        case .authorized(let authorized): permit = authorized
        default: return XCTFail("Expected an approved owner")
        }
        weak let retainedPermit = permit
        XCTAssertTrue(try XCTUnwrap(permit).consumeExecution())
        permit = nil
        XCTAssertNil(retainedPermit)
        copiedClaim.releaseUnapproved()
        let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertTrue(try lock.tryAcquireExisting())
        lock.release()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected abandoned approved execution recovery")
        }
        XCTAssertEqual(recovered.phase, .queued)
        let replay = await observer.authorize(claim: copiedClaim, approval: approval)
        XCTAssertEqual(replay, .ownershipLost)
    }

    @MainActor
    func testExecutionBoundariesHoldOwnershipUntilTerminalPublication() async throws {
        for (index, boundary) in ["authorize", "checkpoint", "complete"].enumerated() {
            let fixture = try makeTransactionFixture(id: 991 + index * 2)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress, profileIdentifier: nil
            )).handle
            let sibling = try makeFixture(id: handle.id + 1, admissionDeadline: clock.date.addingTimeInterval(1))
            _ = try accepted(await bridge.enqueue(ingress: sibling.ingress, profileIdentifier: nil))
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let approval = boundary == "authorize" ? try reviewedApproval(claim) : nil
            let permit = boundary == "authorize" ? nil : try await reviewedExecution(claim)
            var authorizedPermit: ExtensionBridge.ApprovedExecutionPermit?
            clock.setDate(clock.date.addingTimeInterval(2))
            let writes = LockedTestValue(0)
            let expectedOperationURL = operationLockURL(handle)
            let expectedProfileURL = profileURL(handle.profileIdentifier)
            let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                        if url == expectedProfileURL {
                            writes.withValue { $0 += 1 }
                            let competingLock = AuthorityFileLock(fileURL: expectedOperationURL)
                            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
                            let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                            let record = try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })
                            let state = try XCTUnwrap(record["state"] as? [String: Any])
                            XCTAssertEqual(try competingLock.tryAcquireExisting(), state["completed"] != nil)
                            competingLock.release()
                        }
                        try baseIO.replace(data, url)
                    }
                })
            if boundary == "authorize" {
                XCTAssertTrue(claim.adoptForExecution())
                guard case .authorized(let value) = await writer.authorize(claim: claim, approval: try XCTUnwrap(approval)) else {
                    return XCTFail("Expected direct authorization after maintenance")
                }
                authorizedPermit = value
            } else if boundary == "checkpoint" {
                let result = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: writer)
                XCTAssertEqual(result, .persisted)
            } else {
                let result = await completeReviewedExecution(try XCTUnwrap(permit), in: writer)
                XCTAssertEqual(result, .persisted)
            }
            XCTAssertGreaterThan(writes.value, 0)
            let records = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
            let expired = try XCTUnwrap(records.first { $0["id"] as? Int == sibling.request.id })
            XCTAssertNotNil((expired["state"] as? [String: Any])?["completed"])
            let live = try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })
            let expectedPhase = boundary == "authorize" ? "claimed" : boundary == "checkpoint" ? "broadcastPrepared" : "completed"
            XCTAssertNotNil((live["state"] as? [String: Any])?[expectedPhase])
            if let authorizedPermit {
                let abandoned = await bridge.abandon(permit: authorizedPermit)
                XCTAssertEqual(abandoned, .persisted)
            } else if boundary != "complete" {
                let result = await completeReviewedExecution(try XCTUnwrap(permit), in: bridge)
                XCTAssertEqual(result, .persisted)
            }
        }
    }

    @MainActor
    func testExecutorDropsPhysicalLeaseAfterAmbiguousWritesWithoutRepeatingWork() async throws {
        for (operationIndex, broadcasts) in [false, true].enumerated() {
            for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                let fixture = try makeTransactionFixture(id: 997 + operationIndex * 2 + failureIndex)
                let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
                let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
                let approval = try consent.resolve(
                    context: approvalResolutionContextForTesting(
                        action: consent.intent.action,
                        decision: consent.decision,
                        accounts: [try XCTUnwrap(snapshot.request?.authorizedAccount).specificAccount]
                    )
                ).get()
                let processor = StorageExecutionProcessor(broadcasts: broadcasts)
                let sender = StorageBroadcastSender()
                let expectedProfileURL = profileURL(handle.profileIdentifier)
                let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                    configureIO: { io in
                        let baseIO = io
                        io.replace = { data, url in
                            guard url == expectedProfileURL else { return try baseIO.replace(data, url) }
                            if persistsBeforeFailure { try baseIO.replace(data, url) }
                            throw Failure.injectedWrite
                        }
                    })
                let executor = DurableApprovalExecutor(
                    store: writer,
                    environment: .init(
                        requestProcessor: processor,
                        broadcaster: sender,
                        clock: { [clock = clock!] in clock.date }
                    )
                )
                let signing = makeWalletSigningPreparationForTesting(scope: .init(
                    handle: claim.handle,
                    approvedAccount: try XCTUnwrap(approval.signingAccount),
                    signingDeadline: claim.executionDeadline
                ))
                let result = await executor.execute(claim: claim, prepare: { _ -> DurableApprovalExecutor.Preparation<Never> in
                    .ready(consent: consent, signing: signing)
                }, resolve: { _ in .approved(approval) })
                XCTAssertEqual(result, .finished(.retryablePersistenceFailure))
                XCTAssertEqual(processor.calls, 1)
                XCTAssertEqual(sender.calls, 0)
                let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertTrue(try competingLock.tryAcquireExisting())
                competingLock.release()
                guard case .found(let recovered) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected recovered request")
                }
                XCTAssertEqual(recovered.phase, persistsBeforeFailure ? .responded : .queued)
                if persistsBeforeFailure {
                    let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                        handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                    ))
                    if broadcasts {
                        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
                        XCTAssertEqual(delivered as NSDictionary, expected as NSDictionary)
                    } else {
                        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, 4001)
                        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
                    }
                }
            }
        }
    }

    @MainActor
    func testOrdinaryClaimDeadlineRoundTripsAndEndsAtBroadcastCheckpoint() async throws {
        let fixture = try makeTransactionFixture(id: 989)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let firstClaim = try approvalClaim(await bridge.claim(handle: handle))
        defer { firstClaim.releaseUnapproved() }
        let claimedState = try firstStoredState("claimed")
        let approval = try XCTUnwrap(claimedState["approval"] as? [String: Any])
        let ordinary = try XCTUnwrap(approval["ordinary"] as? [String: Any])
        XCTAssertEqual(ordinary["deadline"] as? Date, firstClaim.executionDeadline)
        let claimedRecords = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(claimedRecords.first?["executionDeadline"])

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let first) = await observer.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(first.activeClaimID, firstClaim.claimID)
        let firstPermit = try await reviewedExecution(firstClaim)
        let rolledBack = await observer.abandon(permit: firstPermit.permit)
        XCTAssertEqual(rolledBack, .persisted)
        _ = try firstStoredState("pending")
        clock.setDate(clock.date.addingTimeInterval(1))
        let nextClaim = try approvalClaim(await observer.claim(handle: handle))
        defer { nextClaim.releaseUnapproved() }
        XCTAssertGreaterThan(nextClaim.executionDeadline, firstClaim.executionDeadline)
        guard case .found(let next) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(next.activeClaimID, nextClaim.claimID)
        XCTAssertNotEqual(next.activeClaimID, first.activeClaimID)
        let nextPermit = try await reviewedExecution(nextClaim)
        let checkpointed = await prepareReviewedBroadcast(nextPermit, in: observer)
        XCTAssertEqual(checkpointed, .persisted)
        guard case .found(let committed) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertNil(committed.activeClaimID)
        let broadcastState = try firstStoredState("broadcastPrepared")
        let broadcastApproval = try XCTUnwrap(broadcastState["approval"] as? [String: Any])
        let ordinaryBroadcast = try XCTUnwrap(broadcastApproval["ordinary"] as? [String: Any])
        XCTAssertTrue(ordinaryBroadcast.isEmpty)

        clock.setDate(nextClaim.executionDeadline.addingTimeInterval(1))
        let completed = await completeReviewedExecution(nextPermit, in: observer)
        XCTAssertEqual(completed, .persisted)
        let completedRecords = try XCTUnwrap(try storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(completedRecords.first?["executionDeadline"])
        _ = try firstStoredState("completed")
    }

    @MainActor
    func testExecutionWriteFailuresRecoverAccordingToThePersistedPhase()
        async throws {
        for (operationIndex, checkpointsBroadcast) in [false, true].enumerated() {
            for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                bridge = makeBridge(clock: { [clock = clock!] in clock.date })
                let fixture = try makeTransactionFixture(id: 740 + operationIndex * 2 + failureIndex)
                let handle = try accepted(await bridge.enqueue(
                    ingress: fixture.ingress,
                    profileIdentifier: nil
                )).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                let permit = try await reviewedExecution(claim)
                let failingWriter = makeBridge(
                    clock: { [clock = clock!] in clock.date },
                    configureIO: { io in
                        let baseIO = io
                        io.replace = { data, url in
                        if persistsBeforeFailure {
                            try baseIO.replace(data, url)
                        }
                        throw Failure.injectedWrite
                    }
                    }
                )
                let expectedResponse = checkpointsBroadcast
                    ? notSubmittedResponse(for: fixture.request)
                    : permit.response
                let result: ExtensionBridge.StoreMutationResult
                if checkpointsBroadcast {
                    result = await prepareReviewedBroadcast(permit, in: failingWriter)
                } else {
                    result = await completeReviewedExecution(permit, in: failingWriter)
                }
                XCTAssertEqual(result, .retryablePersistenceFailure)
                let observer = makeBridge(clock: { [clock = clock!] in clock.date })
                guard case .found(let held) = await observer.load(handle: handle) else {
                    return XCTFail("Expected retained failed execution")
                }
                XCTAssertEqual(
                    held.phase,
                    checkpointsBroadcast ? .approving : persistsBeforeFailure ? .responded : .queued
                )

                permit.releaseLease()
                let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
                guard case .found(let recovered) = await restarted.load(handle: handle) else {
                    return XCTFail("Expected recoverable persisted phase")
                }
                XCTAssertEqual(recovered.phase, persistsBeforeFailure ? .responded : .queued)
                if persistsBeforeFailure {
                    let response = try responseJSON(await restarted.prepareResponseDelivery(
                        handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                    ))
                    XCTAssertEqual(
                        NSDictionary(dictionary: response),
                        NSDictionary(dictionary: expectedResponse.json(messages: .testingEnglish))
                    )
                }
            }
        }
    }

    @MainActor
    func testCancellationAtPublicationBoundaryPreservesDurableOutcomes() async throws {
        enum Publication: CaseIterable { case checkpoint, signature, accountGrant }
        enum Outcome: CaseIterable { case canceledBefore, success, failedBeforeWrite, failedAfterWrite }
        var id = 140_000
        for native in [false, true] {
            for publication in Publication.allCases {
                for outcome in Outcome.allCases {
                    id += 1
                    let label = "native=\(native), \(publication), \(outcome)"
                    let host = "publication-\(id).example"
                    let account = authorityTestAccount()
                    let fixture: Fixture
                    switch publication {
                    case .checkpoint:
                        fixture = try makeTransactionFixture(id: id, host: host)
                    case .signature:
                        let transaction = try makeTransactionFixture(id: id, host: host)
                        var raw = transaction.ingress.canonicalPayload.json
                        raw["name"] = "signPersonalMessage"
                        raw["body"] = [
                            "address": account.normalizedAddress, "chainId": "0x1", "object": ["data": "0x48656c6c6f"],
                        ]
                        fixture = try authorityFixture(raw)
                    case .accountGrant:
                        fixture = try makeFixture(id: id, name: "requestAccounts", host: host)
                    }
                    let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
                        .handle
                    let claim: ExtensionBridge.ApprovalClaim
                    if native {
                        let receipt = try await recordNativeDelivery(handle: handle)
                        XCTAssertEqual(receipt, .persisted, label)
                        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                            return XCTFail("Expected delivered request: \(label)")
                        }
                        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, accounts: [account])
                        guard case .claimed(let acquired) = await bridge.claimNativeExecution(consent: consent) else {
                            return XCTFail("Expected native claim: \(label)")
                        }
                        claim = acquired
                        nativeClaimConsents.withValue { $0.append((claim, consent)) }
                    } else {
                        claim = try approvalClaim(await bridge.claim(handle: handle))
                    }
                    let execution = try await reviewedExecution(claim, accounts: [account])
                    let writes = LockedTestValue(0)
                    let profileURL = defaultProfileURL
                    let writer = makeBridge(
                        clock: { [clock = clock!] in clock.date },
                        configureIO: { io in
                            let baseIO = io
                            io.replace = { data, url in
                                guard url == profileURL else { return try baseIO.replace(data, url) }
                                writes.withValue { $0 += 1 }
                                withUnsafeCurrentTask { $0?.cancel() }
                                if outcome != .failedBeforeWrite { try baseIO.replace(data, url) }
                                if outcome != .success { throw Failure.injectedWrite }
                            }
                        })
                    let operation = Task {
                        if outcome == .canceledBefore { withUnsafeCurrentTask { $0?.cancel() } }
                        if publication == .checkpoint {
                            return await prepareReviewedBroadcast(execution, in: writer)
                        }
                        return await completeReviewedExecution(execution, in: writer)
                    }
                    let result = await operation.value
                    XCTAssertTrue(operation.isCancelled, label)
                    switch outcome {
                    case .canceledBefore:
                        XCTAssertEqual(result, .ownershipLost, label)
                        XCTAssertEqual(writes.value, 0, label)
                    case .success:
                        XCTAssertEqual(result, .persisted, label)
                        XCTAssertEqual(writes.value, 1, label)
                    case .failedBeforeWrite, .failedAfterWrite:
                        XCTAssertEqual(result, .retryablePersistenceFailure, label)
                        XCTAssertEqual(writes.value, 1, label)
                    }
                    if publication == .checkpoint, outcome == .success {
                        let dispatch = try XCTUnwrap(execution.dispatch)
                        XCTAssertNotNil(dispatch.consume(), label)
                        XCTAssertNil(dispatch.consume(), label)
                    } else {
                        XCTAssertNil(execution.dispatch, label)
                    }
                    execution.releaseLease()
                    guard case .found(let recovered) = await bridge.load(handle: handle) else {
                        return XCTFail("Expected recoverable publication: \(label)")
                    }
                    let wasWritten = outcome == .success || outcome == .failedAfterWrite
                    XCTAssertEqual(recovered.phase, wasWritten || native ? .responded : .queued, label)
                    if wasWritten {
                        let response = try responseJSON(
                            await bridge.prepareResponseDelivery(
                                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                            ))
                        let expectedResponse: ResponseToExtension
                        switch (publication, outcome) {
                        case (.checkpoint, .failedAfterWrite): expectedResponse = notSubmittedResponse(for: fixture.request)
                        case (.checkpoint, _): expectedResponse = execution.recoveryResponse
                        default: expectedResponse = execution.response
                        }
                        XCTAssertEqual(response as NSDictionary, expectedResponse.json(messages: .testingEnglish) as NSDictionary, label)
                    }
                    if publication == .accountGrant {
                        guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
                        ) else { return XCTFail("Expected retained authority: \(label)") }
                        XCTAssertEqual(authority.ethereumAccount, wasWritten ? account : nil, label)
                    }
                    if recovered.phase == .queued {
                        let freshClaim = try approvalClaim(await bridge.claim(handle: handle))
                        XCTAssertTrue(freshClaim.adoptForExecution(), label)
                        let reused = await bridge.authorize(claim: freshClaim, approval: execution.approval)
                        XCTAssertEqual(reused, .ownershipLost, label)
                        let abandoned = await bridge.abandon(claim: freshClaim)
                        XCTAssertEqual(abandoned, .persisted, label)
                    } else {
                        let terminal = await bridge.claim(handle: handle)
                        XCTAssertEqual(terminal, .responded, label)
                    }
                }
            }
        }
    }

    @MainActor
    func testNativePreparedResultsMayCommitAfterSigningDeadline() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let execution = try await makeExecutableNativePermit(id: 76_070 + index)
            defer { execution.permit.releaseLease() }
            let permit = execution.permit.permit
            XCTAssertTrue(permit.isSigningAuthorized)
            clock.setDate(permit.signingDeadline.addingTimeInterval(1))
            XCTAssertFalse(permit.isSigningAuthorized)
            XCTAssertTrue(permit.isExecuting)

            if checkpointsBroadcast {
                let checkpoint = await prepareReviewedBroadcast(execution.permit)
                XCTAssertEqual(checkpoint, .persisted)
                clock.setDate(permit.executionDeadline)
            }
            let completed = await completeReviewedExecution(execution.permit)
            XCTAssertEqual(completed, .persisted)
            let response = try responseJSON(await bridge.prepareResponseDelivery(
                handle: execution.handle, configurationKey: execution.request.configurationKey, document: testDocumentIdentity
            ))
            XCTAssertEqual(response as NSDictionary, execution.permit.response.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(response["approvalCommitted"] as? Bool, true)
        }
    }

    @MainActor
    func testNativeAuthorizationRequiresObservationTime() async throws {
        let approvedAt = clock.date
        let fixture = try makeTransactionFixture(
            id: 76_080, admissionDeadline: approvedAt.addingTimeInterval(100)
        )
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        clock.setDate(approvedAt.addingTimeInterval(10))
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected native claim") }
        defer { claim.releaseUnapproved() }
        let observedAt = try nativeApproval(claim).context.observedAt
        let approval = try reviewedApproval(claim)
        XCTAssertTrue(claim.adoptForExecution())

        clock.setDate(observedAt.addingTimeInterval(-0.01))
        XCTAssertGreaterThan(clock.date, approval.approvedAt)
        XCTAssertTrue(claim.authority.isWithinClaimLifetime(at: clock.date))
        let rejected = await bridge.authorize(claim: claim, approval: approval)
        XCTAssertEqual(rejected, .ownershipLost)

        clock.setDate(observedAt)
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval) else {
            return XCTFail("Execution must remain eligible at its observation time")
        }
        defer { permit.releaseLease() }
        XCTAssertTrue(permit.consumeExecution())
    }

    @MainActor
    func testNativeCommitRejectsClockRollbackBeforeObservation() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            for (offsetIndex, offset) in [-0.01, 0.0].enumerated() {
                let execution = try await makeExecutableNativePermit(id: 76_090 + index * 2 + offsetIndex)
                defer { execution.permit.releaseLease() }
                guard case .native(_, let context) = execution.permit.authority else {
                    return XCTFail("Expected native execution authority")
                }
                clock.setDate(context.observedAt.addingTimeInterval(offset))
                XCTAssertEqual(execution.permit.permit.isExecuting, offset == 0)
                let result = checkpointsBroadcast
                    ? await prepareReviewedBroadcast(execution.permit)
                    : await completeReviewedExecution(execution.permit)
                XCTAssertEqual(result, offset == 0 ? .persisted : .ownershipLost)
            }
        }
    }

    @MainActor
    func testOrdinaryCommitRejectsClockRollbackBeyondClaimLifetime() async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            for (offsetIndex, offset) in [-0.01, 0.0].enumerated() {
                let fixture = try makeTransactionFixture(id: 76_100 + index * 2 + offsetIndex)
                let handle = try accepted(await bridge.enqueue(
                    ingress: fixture.ingress, profileIdentifier: nil
                )).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                let execution = try await reviewedExecution(claim)
                defer { execution.releaseLease() }
                clock.setDate(claim.executionDeadline.addingTimeInterval(-ExtensionBridge.executionLifetime + offset))
                XCTAssertTrue(execution.permit.isExecuting)
                let result = checkpointsBroadcast
                    ? await prepareReviewedBroadcast(execution)
                    : await completeReviewedExecution(execution)
                XCTAssertEqual(result, offset == 0 ? .persisted : .ownershipLost)
            }
        }
    }

    @MainActor
    func testExecutionDeadlineRejectsCommitAtExactStoreBoundary()
        async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 735 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let permit = try await reviewedExecution(claim)
            let deadline = claim.executionDeadline
            clock.setDate(deadline)

            let result: ExtensionBridge.StoreMutationResult
            if checkpointsBroadcast {
                result = await prepareReviewedBroadcast(permit, in: bridge)
            } else {
                result = await completeReviewedExecution(permit, in: bridge)
            }

            XCTAssertEqual(result, .ownershipLost)
            guard case .found(let retained) = await bridge.load(
                      handle: handle
                  ) else {
                return XCTFail("Expected retained execution")
            }
            XCTAssertEqual(retained.phase, checkpointsBroadcast ? .approving : .queued)
            let rollback = await bridge.abandon(permit: permit.permit)
            XCTAssertEqual(rollback, checkpointsBroadcast ? .persisted : .ownershipLost)
        }
    }

    func testExpiredHeldClaimRetainsOwnershipButCannotComplete() async throws {
        let fixture = try makeFixture(id: 42)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL - 1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL * 2))

        guard case .found(let active) = await bridge.load(handle: handle) else {
            return XCTFail("Expected active approval")
        }
        XCTAssertEqual(active.phase, .approving)

        XCTAssertTrue(claim.adoptForExecution())
        let completion = await bridge.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .ownershipLost)
        claim.releaseUnapproved()
    }

    @MainActor
    func testHeldPreparedBroadcastDoesNotExpireUntilItsLeaseEnds() async throws {
        let fixture = try makeTransactionFixture(id: 43)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        var permit: ReviewedExecution? = try await reviewedExecution(claim)
        _ = try XCTUnwrap(permit).recoveryResponse
        let preparation = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: bridge)
        XCTAssertEqual(preparation, .persisted)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL * 2))

        guard case .pending = await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Expected held prepared broadcast") }

        permit?.releaseLease()
        permit = nil

        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(
            (delivered["error"] as? [String: Any])?["code"] as? Int,
            ProviderResponseError.transactionSubmissionUnknownCode
        )
    }

    @MainActor
    func testExpiredNativeDeadlinePreventsBroadcastCheckpoint() async throws {
        let fixture = try makeTransactionFixture(id: 44)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL - 1))
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        var permit: ReviewedExecution? = try await reviewedExecution(claim)
        clock.setDate(clock.date.addingTimeInterval(2))
        _ = try XCTUnwrap(permit).recoveryResponse
        let preparation = await prepareReviewedBroadcast(try XCTUnwrap(permit), in: bridge)
        XCTAssertEqual(preparation, .ownershipLost)
        guard case .pending = await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Expected checkpoint ownership") }
        permit?.releaseLease()
        permit = nil
        let expired = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((expired["error"] as? [String: Any])?["code"] as? Int, 4001)
    }
}

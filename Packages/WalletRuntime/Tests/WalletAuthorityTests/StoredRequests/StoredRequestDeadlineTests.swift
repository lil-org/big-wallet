import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestDeadlineTests: StoredRequestTestCase {
    func testLargeBackwardClockCorrectionNormalizesPendingForListAndEnqueue() async throws {
        let first = try makeFixture(id: 61)
        let firstHandle = try accepted(await bridge.enqueue(
            ingress: first.ingress,
            profileIdentifier: nil
        )).handle
        clock.setDate(clock.date.addingTimeInterval(-60 * 60))

        guard case .available(let snapshots) = await bridge.list(
            profileIdentifier: nil
        ), let normalized = snapshots[firstHandle] else {
            return XCTFail("Expected normalized pending request")
        }
        XCTAssertEqual(normalized.createdAt, clock.date)
        _ = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 62, host: "second.example").ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(try firstStoredCreatedAt(), clock.date)
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected normalized profile to remain readable")
        }
    }

    func testBackwardClockCorrectionBoundsPopupClaimsWithoutRenewingAdmission() async throws {
        let elapsed = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: elapsed)
        for (index, lifetime) in [ExtensionBridge.requestTTL, 30].enumerated() {
            let fixture = try makeFixture(id: 640 + index, name: "requestAccounts",
                                          admissionDeadline: clock.date.addingTimeInterval(lifetime))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let corrected = clock.date.addingTimeInterval(-3_600)
            let expiry = corrected.addingTimeInterval(lifetime)
            clock.setDate(corrected)
            guard case .found(let pending) = await bridge.load(handle: handle) else {
                return XCTFail("Expected corrected request")
            }
            XCTAssertEqual(pending.createdAt, corrected)
            XCTAssertEqual(pending.request?.admissionDeadline, fixture.request.admissionDeadline)

            let reopened = makeBridge(clock: { [clock = clock!] in clock.date })
            elapsed.value += lifetime - 1
            clock.setDate(expiry.addingTimeInterval(-1))
            let claim = try approvalClaim(await reopened.claim(handle: handle))
            XCTAssertEqual(claim.executionDeadline, expiry)
            let released = await reopened.abandon(claim: claim)
            XCTAssertEqual(released, .persisted)

            elapsed.value += 1
            clock.setDate(expiry)
            guard case .responded = await bridge.claim(handle: handle) else {
                return XCTFail("A corrected request cannot enter another approval after its bounded lifetime")
            }
            let replay = try accepted(await reopened.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            XCTAssertFalse(replay.approvalRequired)
            let response = try responseJSON(await reopened.prepareResponseDelivery(
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
            ))
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
        }
    }

    func testDelayedAdmissionPreservesTheLastSecondAcrossReplayAndRestart() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let uptime = LockedTestValue<TimeInterval>(999)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let original = try makeFixture(id: 650, name: "requestAccounts")
        var raw = original.ingress.canonicalPayload.json
        testClock.setDate(start.addingTimeInterval(-1))
        raw["approvalWindow"] = ["deadline": Int(start.timeIntervalSince1970 * 1_000), "remaining": 1_000]
        let late = try authorityFixture(raw)
        XCTAssertEqual(late.ingress.canonicalPayload.json as NSDictionary, original.ingress.canonicalPayload.json as NSDictionary)
        XCTAssertEqual(late.ingress.fingerprint, original.ingress.fingerprint)
        let admitted = try accepted(await bridge.enqueue(ingress: late.ingress, profileIdentifier: nil))
        XCTAssertTrue(admitted.approvalRequired)

        let reopened = makeBridge(clock: { testClock.date })
        raw["approvalWindow"] = ["deadline": original.request.admissionDeadlineMilliseconds, "remaining": 900_000]
        let retry = try authorityFixture(raw)
        let duplicate = try accepted(await reopened.enqueue(ingress: retry.ingress, profileIdentifier: nil))
        XCTAssertEqual(duplicate.handle, admitted.handle)
        XCTAssertEqual(duplicate.admissionKind, .replay)
        let claim = try approvalClaim(await reopened.claim(handle: admitted.handle))
        XCTAssertLessThanOrEqual(claim.executionDeadline, start)
        XCTAssertEqual(claim.request.admissionDeadline, original.request.admissionDeadline)
        let release = await reopened.abandon(claim: claim)
        XCTAssertEqual(release, .persisted)

        testClock.setDate(start.addingTimeInterval(-3_600))
        uptime.value += 1
        guard case .responded = await bridge.claim(handle: admitted.handle) else {
            return XCTFail("The original elapsed deadline must survive a later rollback")
        }
        let terminal = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
        XCTAssertEqual(terminal.handle, admitted.handle)
        XCTAssertFalse(terminal.approvalRequired)
    }

    func testShorterReplayWindowSurvivesReopenAndCannotBeExtended() async throws {
        enum State: CaseIterable { case queued, delivered, claimed }
        let testClock = try XCTUnwrap(clock)
        let elapsed = LockedTestValue<TimeInterval>(100)
        bridge = makeNonceReservationBridge(uptime: elapsed)
        for (index, state) in State.allCases.enumerated() {
            let start = testClock.date
            let fixture = try makeFixture(id: 654 + index, name: "requestAccounts",
                                          admissionDeadline: start.addingTimeInterval(30))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = state == .claimed ? try approvalClaim(await bridge.claim(handle: handle)) : nil
            if state == .delivered {
                let result = try await recordNativeDelivery(handle: handle)
                XCTAssertEqual(result, .persisted)
            }
            elapsed.value += 5
            testClock.setDate(start.addingTimeInterval(-40))
            var raw = fixture.ingress.canonicalPayload.json
            let cutoff = testClock.date.addingTimeInterval(10)
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 10_000]
            let retry = try authorityFixture(raw)
            let replay = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            XCTAssertTrue(replay.approvalRequired)
            if let claim {
                let release = await bridge.abandon(claim: claim)
                XCTAssertEqual(release, .persisted)
            }

            let reopened = makeBridge(clock: { testClock.date })
            raw["approvalWindow"] = ["deadline": fixture.request.admissionDeadlineMilliseconds, "remaining": 30_000]
            let longer = try authorityFixture(raw)
            let duplicate = try accepted(await reopened.enqueue(ingress: longer.ingress, profileIdentifier: nil))
            XCTAssertEqual(duplicate.handle, handle)
            guard case .found(let pending) = await reopened.load(handle: handle), case .queued = pending.state else {
                return XCTFail("A shorter positive window must preserve the pending request")
            }
            XCTAssertEqual(pending.nativeDeliveryReceipt != nil, state == .delivered)
            XCTAssertEqual(pending.request?.admissionDeadline, fixture.request.admissionDeadline)
            XCTAssertLessThanOrEqual(try XCTUnwrap(pending.pendingWallDeadline), cutoff)
            if state == .delivered {
                testClock.setDate(cutoff)
            } else {
                elapsed.value += 10
                testClock.setDate(start.addingTimeInterval(-3_600))
            }
            guard case .found(let expired) = await reopened.load(handle: handle), case .responded = expired.state else {
                return XCTFail("The shorter replay must expire on either clock without another poll")
            }
        }
    }

    @MainActor
    func testShortenedReplayBeforeOriginalCreationStillAllowsFreshApproval() async throws {
        for native in [false, true] {
            let start = clock.date
            let fixture = try makeFixture(id: native ? 658 : 657, name: "requestAccounts",
                                          host: native ? "native.example" : "popup.example",
                                          admissionDeadline: start.addingTimeInterval(30))
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            clock.setDate(start.addingTimeInterval(-40))
            var raw = fixture.ingress.canonicalPayload.json
            let cutoff = clock.date.addingTimeInterval(10)
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 10_000]
            let retry = try authorityFixture(raw)
            let replay = try accepted(await bridge.enqueue(ingress: retry.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(snapshot.createdAt, clock.date)
            let account = authorityTestAccount()
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, accounts: [account])
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    return XCTFail("A fresh native decision was rejected after the clock correction")
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertLessThanOrEqual(claim.executionDeadline, cutoff)
            let resolved = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision, accounts: [account.specificAccount])).get()
            guard claim.adoptForExecution(), case .authorized(let permit) = await bridge.authorize(claim: claim, approval: resolved),
                  permit.consumeExecution(), let completion = ApprovedCompletion.accountSelection(permit: permit) else {
                return XCTFail("A fresh approval should remain valid until the corrected cutoff")
            }
            let result = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(result, .persisted)
        }
    }

    func testRollbackDuringAdmissionCannotRestoreTimeSpentInTransit() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let original = try makeFixture(id: 651, name: "requestAccounts")
        var raw = original.ingress.canonicalPayload.json
        raw["approvalWindow"] = ["deadline": Int(start.timeIntervalSince1970 * 1_000) + 1_000, "remaining": 1_000]
        testClock.advance(by: 800_000_000)
        let delayed = try authorityFixture(raw)
        let target = defaultProfileURL
        let reads = LockedTestValue(0)
        let store = makeBridge(clock: { testClock.date }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if url == target, reads.increment() == 1 {
                    testClock.advanceUptime(by: 300_000_000)
                    testClock.setDate(start.addingTimeInterval(0.1))
                }
                return data
            }
        })

        guard case .expired = await store.enqueue(ingress: delayed.ingress, profileIdentifier: nil) else {
            return XCTFail("Only 200 ms remained at receipt")
        }
        XCTAssertGreaterThan(reads.value, 0)
        guard case .available(let entries) = await store.list(profileIdentifier: nil) else { return XCTFail("Missing queue") }
        XCTAssertTrue(entries.isEmpty)
    }

    func testDeliveryDelayAndRollbackCannotExtendTheDocumentApprovalWindow() async throws {
        let start = clock.date
        let original = try makeFixture(id: 651, name: "requestAccounts")
        var raw = original.ingress.canonicalPayload.json
        let cutoff = start.addingTimeInterval(30)
        raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": 30_000]
        let delayed = try authorityFixture(raw)
        clock.setDate(cutoff)
        guard case .expired = await bridge.enqueue(ingress: delayed.ingress, profileIdentifier: nil) else {
            return XCTFail("An attempt that expired in transit must not create an approval")
        }
        guard case .available(let entries) = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected an empty queue")
        }
        XCTAssertTrue(entries.isEmpty)

        let next = try makeFixture(id: 652, name: "requestAccounts")
        raw = next.ingress.canonicalPayload.json
        raw["approvalWindow"] = ["deadline": next.request.admissionDeadlineMilliseconds, "remaining": 30_000]
        let bounded = try authorityFixture(raw)
        clock.setDate(start)
        let admitted = try accepted(await bridge.enqueue(ingress: bounded.ingress, profileIdentifier: nil))
        let claim = try approvalClaim(await bridge.claim(handle: admitted.handle))
        defer { claim.releaseUnapproved() }
        XCTAssertLessThanOrEqual(claim.executionDeadline, cutoff)
    }

    func testSleepCountsTowardApprovalExpiryAfterClockCorrectionAndReopen() async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let elapsed = LockedTestValue<TimeInterval>(100)
        let fixture = try makeFixture(id: 653, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let writer = makeBridge(clock: { testClock.date }, systemUptime: { 10 }, continuousTime: { elapsed.value })
        let handle = try accepted(await writer.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        elapsed.value += 45
        testClock.setDate(start.addingTimeInterval(15))
        let reopened = makeBridge(clock: { testClock.date }, systemUptime: { 10 }, continuousTime: { elapsed.value })
        guard case .responded = await reopened.claim(handle: handle) else {
            return XCTFail("Sleep must count toward the original approval deadline")
        }
        let replay = try accepted(await reopened.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
    }

    func testSlowProfileReadCannotRestoreTimeAfterClockCorrection() async throws {
        try await assertExpiryDuringSlowProfileRead { reader, handle, _ in
            guard case .found(let snapshot) = await reader.load(handle: handle) else { return XCTFail("Missing request") }
            XCTAssertEqual(snapshot.phase, .responded)
        }
    }

    func testInteractivePollCannotRestoreTimeAfterClockCorrectionDuringProfileRead() async throws {
        try await assertExpiryDuringSlowProfileRead { reader, handle, configurationKey in
            let response = try responseJSON(await reader.pollResponse(
                handle: handle, configurationKey: configurationKey, maintenance: .interactive, document: testDocumentIdentity
            ))
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
        }
    }

    func testLateAndRepeatedClockCorrectionsCannotRestartThePendingLifetime() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeFixture(id: 643, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        for (elapsed, wallOffset) in [(25, 5), (27, -3600), (29, -7200)] {
            uptime.value = 100 + Double(elapsed)
            testClock.setDate(start.addingTimeInterval(Double(wallOffset)))
            let reader = makeBridge(clock: { testClock.date })
            let claim = try approvalClaim(await reader.claim(handle: handle))
            XCTAssertEqual(claim.executionDeadline, testClock.date.addingTimeInterval(Double(30 - elapsed)))
            let released = await reader.abandon(claim: claim)
            XCTAssertEqual(released, .persisted)
        }
        uptime.value = 130
        guard case .responded = await bridge.claim(handle: handle) else {
            return XCTFail("A clock rollback renewed approval after the elapsed admission deadline")
        }
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
    }

    @MainActor
    func testReplayFromAnotherBridgeExpiresNativeClaimDuringCatalogRefresh() async throws {
        let testClock = try XCTUnwrap(clock)
        let observer = makeBridge(clock: { testClock.date })
        let account = authorityTestAccount()
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()),
                                          orderedAccounts: [account.specificAccount])
        for remaining in [0, 30] {
            let fixture = try makeFixture(id: 659 + remaining, name: "requestAccounts")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let receipt = try await recordNativeDelivery(handle: handle)
            XCTAssertEqual(receipt, .persisted)
            guard case .found(let pending) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(pending, approvedAt: testClock.date, accounts: [account])
            let processor = StorageExecutionProcessor(broadcasts: false)
            let release = TestGate<Void>()
            let cancelled = LockedTestValue(false)
            var refreshing = false
            let finalizer = NativeApprovalFinalizer(store: bridge, executionEnvironment: .init(
                requestProcessor: processor, broadcaster: StorageBroadcastSender(), clock: { testClock.date },
                waitForClaimObservation: { try await testClock.sleep(for: UInt64(($0 / .nanoseconds(1)).rounded(.up))) }
            ), refreshWalletCatalog: {
                refreshing = true
                defer { refreshing = false }
                await withTaskCancellationHandler {
                    await release.wait()
                } onCancel: { cancelled.value = true }
                return catalog
            }, makeSigningPreparation: { makeWalletSigningPreparationForTesting(scope: $0) },
            networkResolver: { _ in XCTFail("An expired native claim must not resolve the network"); return .unavailable },
            customDefinitionResult: { _ in .unavailable })
            var result: NativeApprovalOperation.Result?
            let task = Task { result = await finalizer.attempt(consent: consent) }
            defer { task.cancel(); release.resolve(()) }
            guard await expectEventually({ refreshing }) else { return }

            var raw = fixture.ingress.canonicalPayload.json
            let cutoff = testClock.date.addingTimeInterval(TimeInterval(remaining))
            raw["approvalWindow"] = ["deadline": Int(cutoff.timeIntervalSince1970 * 1_000), "remaining": remaining * 1_000]
            raw["replayOnly"] = remaining == 0
            let replay = try authorityFixture(raw)
            let admission = await observer.enqueue(ingress: replay.ingress, profileIdentifier: nil)
            if remaining == 0 {
                guard case .unavailable = admission else { return XCTFail("Replay must wait for the native claim") }
            } else {
                let duplicate = try accepted(admission)
                XCTAssertEqual(duplicate.handle, handle)
                XCTAssertTrue(duplicate.approvalRequired)
            }
            guard await expectEventually({ !testClock.pendingSleeps.isEmpty }) else { return }
            testClock.advance(by: 1_000_000_000)
            if remaining > 0 {
                guard await expectEventually({ !testClock.pendingSleeps.isEmpty }) else { return }
                XCTAssertFalse(cancelled.value)
                XCTAssertNil(result)
                testClock.advance(to: cutoff)
            }
            guard await expectEventually({ cancelled.value && result != nil }) else { return }
            XCTAssertEqual(result, .interruptionRequired)
            XCTAssertTrue(refreshing)
            XCTAssertFalse(consent.authorizationIsAvailable)
            XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
            guard case .responded = await observer.claim(handle: handle) else {
                return XCTFail("The expired native claim must be terminal before the late refresh returns")
            }
            release.resolve(())
            guard await expectEventually({ !refreshing }) else { return }
            XCTAssertEqual(processor.calls, 0)
        }
    }

    @MainActor
    func testExecutorStagesShareTheOriginalElapsedClaimDeadline() async throws {
        let testClock = try XCTUnwrap(clock)
        bridge = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: .init(messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant })
        ))
        let fixture = try makeFixture(id: 649, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        testClock.advance(by: 60_000_000_000)
        testClock.setDate(testClock.date.addingTimeInterval(-40))
        let executor = DurableApprovalExecutor(store: bridge, environment: .init(
            requestProcessor: StorageExecutionProcessor(broadcasts: false), broadcaster: StorageBroadcastSender(),
            clock: { testClock.date }
        ))
        let outcome = await executor.execute(claim: claim, prepare: { context -> DurableApprovalExecutor.Preparation<Bool> in
            let first = await context.runBeforeDeadline {
                testClock.advance(by: 90_000_000_000)
                return true
            }
            guard case .stopped = first else { return .stopped(false) }
            let next = await context.runBeforeDeadline {
                XCTFail("An elapsed claim cannot start more work")
                return true
            }
            guard case .stopped = next else { return .stopped(false) }
            return .stopped(true)
        }, resolve: { _ in
            XCTFail("An elapsed claim cannot resolve consent")
            return .abandon
        })
        XCTAssertEqual(outcome, .preparationStopped(reason: true, release: .persisted))
        XCTAssertLessThan(testClock.date, claim.executionDeadline)
    }

    @MainActor
    func testPopupAndNativeGrantRetriesCannotRenewElapsedClaimLifetime() async throws {
        for native in [false, true] {
            let testClock = try XCTUnwrap(clock)
            let attempts = LockedTestValue(0)
            let releases = LockedTestValue(0)
            bridge = ExtensionBridge(store: ExtensionRequestFileStore(
                rootURL: rootURL, directoryBoundary: rootURL, dependencies: .init(
                    messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant },
                    accountAvailability: { _ in .init(validate: { true }, release: { releases.increment() }) },
                    networkAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                        if attempts.increment() == 1 { throw .busy }
                        testClock.advance(by: 110_000_000_000)
                        return .init(validate: { true })
                    }
                )
            ))
            let fixture = try makeFixture(id: native ? 646 : 645, name: "requestAccounts")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let account = authorityTestAccount()
            let consent = try Self.reviewedConsent(snapshot, approvedAt: testClock.date, accounts: [account])
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    throw Failure.expectedValue
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            let resolved = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision, accounts: [account.specificAccount])).get()
            guard claim.adoptForExecution(), case .authorized(let permit) = await bridge.authorize(claim: claim, approval: resolved),
                  permit.consumeExecution(), let completion = ApprovedCompletion.accountSelection(permit: permit) else {
                throw Failure.expectedValue
            }
            testClock.advance(by: 40_000_000_000)
            testClock.setDate(testClock.date.addingTimeInterval(-20))
            XCTAssertEqual(claim.deadline.remaining(at: testClock.date), .seconds(110))
            let result = await bridge.complete(permit: permit, result: completion)
            XCTAssertEqual(result, .ownershipLost)
            XCTAssertEqual(attempts.value, 2)
            XCTAssertEqual(releases.value, 2)
            XCTAssertLessThan(testClock.date, claim.executionDeadline)
            XCTAssertLessThan(testClock.date, fixture.request.admissionDeadline)
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(
                configurationKey: fixture.request.configurationKey, profileIdentifier: nil
            ) else { return XCTFail("Expected current authority") }
            XCTAssertNil(authority.ethereumAccount)
        }
    }

    @MainActor
    func testElapsedClaimDeadlineBlocksOnlyUncommittedBroadcasts() async throws {
        for committed in [false, true] {
            let testClock = try XCTUnwrap(clock)
            bridge = ExtensionBridge(store: ExtensionRequestFileStore(
                rootURL: rootURL, directoryBoundary: rootURL,
                dependencies: .init(messages: .testingEnglish, clock: { testClock.date }, monotonicClock: { testClock.instant })
            ))
            let fixture = try makeTransactionFixture(id: committed ? 648 : 647)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, automaticNonce: committed ? "0x1" : "0x0")
            defer { execution.releaseLease() }
            if committed {
                let checkpoint = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(checkpoint, .persisted)
            }
            testClock.advanceUptime(by: 150_000_000_000)
            XCTAssertLessThan(testClock.date, claim.executionDeadline)
            if committed {
                XCTAssertTrue(execution.permit.canRetryCompletion)
                let broadcast = try XCTUnwrap(execution.broadcast)
                let sent = await broadcast.dispatch(using: try XCTUnwrap(execution.dispatch), broadcaster: StorageBroadcastSender())
                let completed = await completeReviewedExecution(execution, result: try XCTUnwrap(sent))
                XCTAssertEqual(completed, .persisted)
            } else {
                XCTAssertFalse(execution.permit.isExecuting)
                XCTAssertFalse(execution.permit.canRetryCompletion)
                let checkpoint = await prepareReviewedBroadcast(execution)
                XCTAssertEqual(checkpoint, .ownershipLost)
            }
        }
    }

    @MainActor
    func testElapsedAdmissionDeadlineStopsAClaimAfterWallClockRollback() async throws {
        let uptime = LockedTestValue<TimeInterval>(100)
        let testClock = try XCTUnwrap(clock)
        bridge = makeNonceReservationBridge(uptime: uptime)
        let fixture = try makeTransactionFixture(id: 644, admissionDeadline: testClock.date.addingTimeInterval(30))
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        testClock.setDate(testClock.date.addingTimeInterval(-10))
        uptime.value = 130
        let result = await prepareReviewedBroadcast(execution)
        XCTAssertEqual(result, .ownershipLost)
    }

    func testPopupClaimExpiresWhenProfileReadCrossesCorrectedDeadline() async throws {
        let fixture = try makeFixture(id: 642, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let testClock = try XCTUnwrap(clock)
        testClock.setDate(testClock.date.addingTimeInterval(-3_600))
        guard case .found(let corrected) = await bridge.load(handle: handle) else {
            return XCTFail("Expected corrected request")
        }
        let expiry = corrected.createdAt.addingTimeInterval(ExtensionBridge.requestTTL)
        testClock.setDate(expiry.addingTimeInterval(-0.01))
        let target = defaultProfileURL
        let reopened = makeBridge(clock: { testClock.date }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let result = readSnapshot(url, maximumBytes)
                if url == target { testClock.setDate(expiry) }
                return result
            }
        })
        guard case .responded = await reopened.claim(handle: handle) else {
            return XCTFail("A stale profile read must not produce an approval claim")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
    }

    func testBackwardClockCorrectionPreservesDeduplicationUntilAdmissionCutoff() async throws {
        useSimulatedUptime()
        let fixture = try makeFixture(id: 63)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let admissionCutoff = clock.date.addingTimeInterval(
            ExtensionBridge.requestTTL +
                ExtensionBridge.admissionDeadlineFutureSkew
        )
        clock.setDate(clock.date.addingTimeInterval(
            -(ExtensionBridge.responseExpiry - 10 * 60)
        ))

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        _ = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        _ = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        let retry = try accepted(await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, handle)
        XCTAssertFalse(retry.approvalRequired)

        clock.setDate(admissionCutoff)
        guard case .expired = await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected retry expiry after deduplication cutoff") }
        guard case .missing = await observer.load(handle: handle) else {
            return XCTFail("Expected completed response retirement")
        }
    }

    func testLargeBackwardClockCorrectionFailsClosedAtCompletedByteCapacity() async throws {
        let completed = try await fillCompletedByteCapacity()
        let retained = try XCTUnwrap(completed.first)
        clock.setDate(clock.date.addingTimeInterval(-ExtensionBridge.responseExpiry * 2))
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 1000, host: "corrected.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected corrected-clock byte-capacity rejection") }
        let retry = try accepted(await observer.enqueue(
            ingress: retained.fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(retry.handle, retained.handle)
        XCTAssertFalse(retry.approvalRequired)
        guard case .found = await observer.load(handle: retained.handle) else {
            return XCTFail("Expected far-future completion retention")
        }
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, completed.count)
    }

    private func assertExpiryDuringSlowProfileRead(
        _ read: (ExtensionBridge, RequestHandle, String) async throws -> Void
    ) async throws {
        let testClock = try XCTUnwrap(clock)
        let start = testClock.date
        let elapsed = LockedTestValue<TimeInterval>(100)
        let target = defaultProfileURL
        let writer = makeBridge(clock: { testClock.date }, continuousTime: { elapsed.value })
        let fixture = try makeFixture(id: 643, name: "requestAccounts", admissionDeadline: start.addingTimeInterval(30))
        let handle = try accepted(await writer.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle

        elapsed.value = 101
        testClock.setDate(start.addingTimeInterval(29))
        let reader = makeBridge(clock: { testClock.date }, continuousTime: { elapsed.value }, configureIO: { io in
            let readSnapshot = io.readSnapshot
            io.readSnapshot = { url, maximumBytes in
                let data = readSnapshot(url, maximumBytes)
                if url == target {
                    elapsed.value = 103
                    testClock.setDate(start.addingTimeInterval(3))
                }
                return data
            }
        })

        try await read(reader, handle, fixture.request.configurationKey)
        let reopened = makeBridge(clock: { testClock.date }, continuousTime: { elapsed.value })
        guard case .responded = await reopened.claim(handle: handle) else {
            return XCTFail("The last second elapsed during the profile read")
        }
    }

    private func firstStoredCreatedAt() throws -> Date {
        let profile = try storedProfile()
        let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
        return try XCTUnwrap(records.first?["createdAt"] as? Date)
    }
}

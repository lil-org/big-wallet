import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestResponseTests: StoredRequestTestCase {
    func testRecoveryDiscoveryDescribesStoredStatesAndRequiresExactIdentity()
        async throws {
        let pending = try makeManualFixture(
            id: 430,
            enqueueAttempt: attempt(for: 430)
        )
        let pendingHandle = try accepted(await bridge.enqueue(
            ingress: pending.ingress,
            profileIdentifier: nil
        )).handle
        let approved = try makeManualFixture(
            id: 431,
            enqueueAttempt: attempt(for: 431),
            host: "approved.example",
            configurationKey: "https://approved.example"
        )
        let approvedHandle = try accepted(await bridge.enqueue(
            ingress: approved.ingress,
            profileIdentifier: nil
        )).handle
        let delivered = try await recordNativeDelivery(handle: approvedHandle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: approvedHandle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        let completed = try makeManualFixture(
            id: 432,
            enqueueAttempt: attempt(for: 432),
            host: "completed.example",
            configurationKey: "https://completed.example"
        )
        let completedHandle = try accepted(await bridge.enqueue(
            ingress: completed.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(handle: completedHandle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let ordinary = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 433).ingress,
            profileIdentifier: nil
        )).handle
        let foreignProfile = UUID()
        let foreign = try accepted(await bridge.enqueue(
            ingress: try profileFixture(pending, profileIdentifier: foreignProfile).ingress,
            profileIdentifier: foreignProfile
        )).handle

        let page = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: page.map {
            ($0.handle, $0.phase)
        }), [pendingHandle: .queued, approvedHandle: .approving,
             completedHandle: .responded, ordinary: .queued])
        XCTAssertEqual(Set(page.filter(\.manual).map(\.handle)), [
            pendingHandle, approvedHandle, completedHandle,
        ])
        XCTAssertTrue(page.allSatisfy { $0.handle.profileIdentifier == nil })
        let pendingDescriptor = try XCTUnwrap(page.first { $0.handle == pendingHandle })
        XCTAssertEqual(pendingDescriptor.configurationKey, pending.request.configurationKey)
        guard case .found(let completedSnapshot) = await bridge.load(handle: completedHandle) else {
            return XCTFail("Expected completed switch snapshot")
        }
        XCTAssertNil(completedSnapshot.request)
        XCTAssertEqual(completedSnapshot.phase, .responded)

        for (handle, origin) in [
            (pendingHandle, "https://other.example"),
            (RequestHandle(
                id: foreign.id,
                token: foreign.token,
                profileIdentifier: nil
            ), pending.request.configurationKey),
        ] {
            guard case .missing = await bridge.responseStatus(
                handle: handle,
                configurationKey: origin, access: .worker
            ) else { return XCTFail("Status reads must require exact origin and profile") }
        }
        let acknowledged = await bridge.acknowledgeResponse(
            handle: completedHandle,
            configurationKey: completed.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        guard case .found(let acknowledgedSnapshot) = await bridge.load(handle: completedHandle) else {
            return XCTFail("Acknowledged responses must remain readable")
        }
        XCTAssertEqual(acknowledgedSnapshot.phase, .responded)
        let acknowledgedStatus = await bridge.responseStatus(
            handle: completedHandle,
            configurationKey: completed.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledgedStatus, .ready)
        let remaining = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Set(remaining.map(\.handle)), [pendingHandle, approvedHandle, ordinary])
        let foreignPage = try recoveryRequests(await bridge.listRecoveryRequests(
            profileIdentifier: foreignProfile
        ))
        XCTAssertEqual(foreignPage.map(\.handle), [foreign])

        try Data("corrupt profile".utf8).write(to: defaultProfileURL, options: .atomic)
        guard case .unavailable = await bridge.listRecoveryRequests(profileIdentifier: nil) else {
            return XCTFail("Corrupt storage must not look like an empty recovery queue")
        }
        guard case .unavailable = await bridge.load(handle: completedHandle) else {
            return XCTFail("Corrupt storage must not look like a missing request")
        }
    }

    func testSequentialCompletionsKeepReplayWithoutExhaustingActiveCapacity() async throws {
        var completed = [(fixture: Fixture, handle: RequestHandle)]()
        for id in 0..<64 {
            let fixture = try makeFixture(id: id)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let result = await bridge.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(result, .persisted)
            completed.append((fixture, handle))
        }
        let oldest = try XCTUnwrap(completed.first)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let replay = try accepted(await observer.enqueue(
            ingress: oldest.fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(replay.handle, oldest.handle)
        XCTAssertFalse(replay.approvalRequired)
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            handle: oldest.handle, configurationKey: oldest.fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(recovered["result"] as? String, "0xsigned")

        var activeHandles = Set<RequestHandle>()
        for id in 1000..<(1000 + ExtensionBridge.maximumRequestsPerHost) {
            activeHandles.insert(try accepted(await observer.enqueue(
                ingress: makeFixture(id: id).ingress,
                profileIdentifier: nil
            )).handle)
        }
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 2000).ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged per-origin active limit") }
        for id in 3000..<(3000 + ExtensionBridge.maximumRequests - activeHandles.count) {
            activeHandles.insert(try accepted(await observer.enqueue(
                ingress: makeFixture(id: id, host: "other.example").ingress,
                profileIdentifier: nil
            )).handle)
        }
        guard case .rejected = await observer.enqueue(
            ingress: try makeFixture(id: 4000, host: "third.example").ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged global active limit") }
        guard case .available(let snapshots) = await observer.list(profileIdentifier: nil)
        else { return XCTFail("Expected bounded snapshots") }
        XCTAssertEqual(snapshots.count, ExtensionBridge.maximumRetainedRequests)
        XCTAssertTrue(activeHandles.isSubset(of: Set(snapshots.keys)))
        XCTAssertNotNil(snapshots[oldest.handle])
        let newest = try XCTUnwrap(completed.last)
        XCTAssertNil(snapshots[newest.handle])
        guard case .found = await observer.load(handle: newest.handle) else {
            return XCTFail("Expected unlisted completion to remain replayable")
        }
    }

    @MainActor
    func testReleaseDuringRevokedClaimPreservesLockCleanup() async throws {
        useSimulatedUptime()
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_020)
        let signing = try await admittedSigning(account, id: 60_021)
        let key = signing.request.configurationKey
        let handle = signing.handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let file = operationLockURL(handle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        guard case .snapshot(let current) = await bridge.configurationSnapshot(configurationKey: key, profileIdentifier: nil),
              case .revoked = await bridge.revoke(configurationKey: key, provider: .ethereum, attempt: attempt(for: 60_023),
                                                expected: current.version, profileIdentifier: nil) else { return XCTFail("Expected revocation") }
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, 4100)
        let access = NativeRequestContext.ResponseAccess.document(testDocumentIdentity)
        let ack = await bridge.acknowledgeResponse(handle: handle, configurationKey: key, access: access)
        XCTAssertEqual(ack, .persisted)
        let release = await bridge.releaseResponse(handle: handle, configurationKey: key, access: access)
        XCTAssertEqual(release, .retryablePersistenceFailure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        _ = await bridge.abandon(claim: claim)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry + 1))
        await bridge.performMaintenance(profileIdentifier: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Orphaned lock remains after revocation, release, abandon and expiry")
    }

    func testOnlyTheOriginalDocumentCanReleaseAnOrdinaryResponse() async throws {
        useSimulatedUptime()
        let fixture = try makeFixture(id: 80_101)
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .document(let document) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let owner = NativeRequestContext.ResponseAccess.document(document)
        let foreign = NativeRequestContext.ResponseAccess.document(.init(tabID: document.tabID, frameID: 0,
            documentID: document.documentID, documentSession: String(repeating: "f", count: 32)))
        let store = removalStore()
        XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: key, access: owner), .ownershipLost)
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        XCTAssertEqual(store.delivery.acknowledgeResponse(handle: handle, configurationKey: key, access: .popup), .persisted)
        let before = try Data(contentsOf: defaultProfileURL)
        for access in [foreign, .popup, .worker] {
            XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: key, access: access), .ownershipLost)
        }
        for other in [RequestHandle(id: handle.id, token: handle.token, profileIdentifier: UUID()),
                      RequestHandle(id: handle.id + 1, token: handle.token, profileIdentifier: nil),
                      RequestHandle(id: handle.id, token: .init(value: UUID()), profileIdentifier: nil)] {
            XCTAssertEqual(store.delivery.releaseResponse(handle: other, configurationKey: key, access: owner), .ownershipLost)
        }
        XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: "https://other.example", access: owner), .ownershipLost)
        let failed = removalStore { io in io.replace = { _, _ in throw Failure.injectedWrite } }
        XCTAssertEqual(failed.delivery.releaseResponse(handle: handle, configurationKey: key, access: owner), .retryablePersistenceFailure)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        let replay = try responseJSON(store.delivery.prepareResponseDelivery(handle: handle, configurationKey: key, document: document))
        XCTAssertEqual(replay["result"] as? String, "0xsigned")

        XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: key, access: owner), .persisted)
        let after = try Data(contentsOf: defaultProfileURL)
        let state = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: after)
        XCTAssertTrue(state.records.isEmpty)
        XCTAssertTrue(state.origins.isEmpty)
        XCTAssertEqual(state.releasedAttempts.map(\.enqueueAttempt), [fixture.request.enqueueAttempt])
        let marker = try XCTUnwrap(state.releasedAttempts.first)
        XCTAssertLessThanOrEqual(try ExtensionRequestProfileCodec.encode(marker).count, ExtensionRequestProfile.ReleasedAttempt.storageCharge)
        XCTAssertLessThan(after.count, before.count)
        let restarted = removalStore()
        XCTAssertEqual(restarted.delivery.releaseResponse(handle: handle, configurationKey: key, access: owner), .persisted)
        XCTAssertEqual(restarted.delivery.releaseResponse(handle: handle, configurationKey: key, access: foreign), .ownershipLost)
        XCTAssertEqual(restarted.delivery.responseStatus(handle: handle, configurationKey: key, access: owner), .missing)
        guard case .missing = restarted.execution.load(handle: handle),
              case .missing = restarted.delivery.prepareResponseDelivery(handle: handle, configurationKey: key, document: document),
              case .rejected = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)
        else { return XCTFail("A released attempt must never recreate the request") }
        let changed = try makeFixture(id: 80_102, enqueueAttempt: fixture.request.enqueueAttempt)
        guard case .rejected = await bridge.enqueue(ingress: changed.ingress, profileIdentifier: nil) else {
            return XCTFail("A reused attempt must not admit a different request")
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), after)
        let retryWindow = ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew
        clock.advanceUptime(by: UInt64(retryWindow * 1_000_000_000))
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
        restarted.performMaintenance(profileIdentifier: nil)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), after)
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.admissionDeadlineFutureSkew))
        XCTAssertEqual(restarted.delivery.releaseResponse(handle: handle, configurationKey: key, access: owner), .ownershipLost)
        guard case .expired = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
            return XCTFail("An expired marker must give way to the original admission deadline")
        }
        XCTAssertTrue(try PropertyListDecoder().decode(ExtensionRequestProfile.State.self,
            from: Data(contentsOf: defaultProfileURL)).releasedAttempts.isEmpty)
    }

    func testClockJumpDuringReleaseOrMaintenanceCannotReadmitADeliveredRequest() async throws {
        useSimulatedUptime()
        let start = clock.date
        let future = start.addingTimeInterval(ExtensionBridge.requestTTL + ExtensionBridge.admissionDeadlineFutureSkew + 1)
        for (index, jumpBeforeRelease) in [false, true].enumerated() {
            let fixture = try makeFixture(id: 80_103 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let result = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(result, .persisted)
            if jumpBeforeRelease { clock.setDate(future) }
            let released = await bridge.releaseResponse(handle: handle, configurationKey: fixture.request.configurationKey,
                                                        access: .document(testDocumentIdentity))
            XCTAssertEqual(released, .persisted)
            clock.setDate(future)
            removalStore().performMaintenance(profileIdentifier: nil)
            clock.setDate(start)
            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .rejected = await restarted.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
                return XCTFail("A wall-clock correction must not reopen a delivered request")
            }
        }
    }

    func testClockJumpBeforeReleasePreservesTheOriginalResponseAcrossRestart() async throws {
        useSimulatedUptime()
        let fixture = try makeFixture(id: 80_105)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let result = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(result, .persisted)
        let acknowledged = await bridge.acknowledgeResponse(
            handle: handle, configurationKey: fixture.request.configurationKey, access: .document(testDocumentIdentity)
        )
        XCTAssertEqual(acknowledged, .persisted)
        let start = clock.date
        clock.setDate(start.addingTimeInterval(ExtensionBridge.responseExpiry + 1))
        await bridge.performMaintenance(profileIdentifier: nil)
        clock.setDate(start)

        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        let replay = try accepted(await restarted.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertFalse(replay.approvalRequired)
        let response = try responseJSON(await restarted.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(response["result"] as? String, "0xsigned")
    }

    func testRebootHidesExpiredOrdinaryResponseWithoutReopeningItsAdmission() async throws {
        let uptime = LockedTestValue<TimeInterval>(7_200)
        configurationUptime = { uptime.value }
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        let start = clock.date
        let fixture = try makeFixture(id: 80_106)
        let key = fixture.request.configurationKey
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)

        clock.setDate(start.addingTimeInterval(ExtensionBridge.responseExpiry))
        uptime.value = 20
        let store = removalStore()
        let access = NativeRequestContext.ResponseAccess.document(testDocumentIdentity)
        XCTAssertEqual(store.delivery.responseStatus(handle: handle, configurationKey: key, access: access), .ready)
        guard case .available(let queue) = store.list(profileIdentifier: nil) else {
            return XCTFail("An expired reply must not block the popup")
        }
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(try recoveryRequests(store.listRecoveryRequests(profileIdentifier: nil)).isEmpty)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup), .missing)
        XCTAssertEqual(store.delivery.applyCompletedResponses([
            .init(id: handle.id, configurationKey: key, token: handle.token)
        ], profileIdentifier: nil), [.missing])
        guard case .expired = store.delivery.prepareResponseDelivery(handle: handle, configurationKey: key, document: testDocumentIdentity) else {
            return XCTFail("The retained admission must not expose the expired reply")
        }
        let poller = maintenancePoller(store)
        for mode in [ResponseMaintenance.none, .interactive] {
            guard case .missing = await poller.poll(handle: handle, configurationKey: key, maintenance: mode,
                                                     document: testDocumentIdentity) else {
                return XCTFail("Expiry must end polling")
            }
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        clock.setDate(start)
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertEqual(replay.handle, handle)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup), .ready)
        let response = try responseJSON(store.delivery.prepareResponseDelivery(handle: handle, configurationKey: key, document: testDocumentIdentity))
        XCTAssertEqual(response["result"] as? String, "0xsigned")
    }

    func testCompletionDropsTheActiveAccountBindingAndKeepsTheSiteGrant() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 80_110)
        let fixture = try makeFixture(id: 80_111, name: "signPersonalMessage")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        func record() throws -> ExtensionRequestProfile.Record {
            let state = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
            return try XCTUnwrap(state.records.first { $0.handle == handle })
        }
        XCTAssertEqual(try record().authorizedAccount, account)
        let completion = await bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        XCTAssertNil(try record().authorizedAccount)
        let stored = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        XCTAssertTrue(stored.allSatisfy { $0["authorizedAccount"] == nil })
        let grant = try await removalSnapshot()
        XCTAssertEqual(grant.ethereumAccount, account)
        guard case .document(let owner) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let store = removalStore()
        XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: fixture.request.configurationKey, access: .document(owner)), .persisted)
        let retained = try await removalSnapshot()
        XCTAssertEqual(retained.ethereumAccount, account)
    }

    func testDamagedReleaseEvidenceCannotReopenAnAttempt() async throws {
        let fixture = try makeFixture(id: 80_115)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        guard case .document(let owner) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        let store = removalStore()
        XCTAssertEqual(store.delivery.releaseResponse(handle: handle, configurationKey: fixture.request.configurationKey, access: .document(owner)), .persisted)
        var profile = try storedProfile()
        let attempts = try XCTUnwrap(profile["releasedAttempts"] as? [[String: Any]])
        let marker = try XCTUnwrap(attempts.first)
        var damaged = marker
        damaged["ownerDigest"] = Data()
        var invalidTime = marker
        invalidTime["admissionContinuousTime"] = -1
        for invalid in [[marker, marker], [damaged], [invalidTime]] {
            profile["releasedAttempts"] = invalid
            let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .binary, options: 0)
            try data.write(to: defaultProfileURL, options: .atomic)
            guard case .unavailable = store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil) else {
                return XCTFail("Invalid release markers must make the profile unavailable")
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), data)
        }
    }

    func testRecoveryReadsOneSnapshotPerPassRegardlessOfQueueDepth() async throws {
        let target = defaultProfileURL
        let reads = LockedTestValue(0)
        let writes = LockedTestValue(0)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let base = io
            io.readSnapshot = { url, limit in
                if url == target { reads.increment() }
                return base.readSnapshot(url, limit)
            }
            io.replace = { data, url in
                if url == target { writes.increment() }
                try base.replace(data, url)
            }
        })
        for index in 0..<ExtensionBridge.maximumRequests {
            let host = "site-\(index / ExtensionBridge.maximumRequestsPerHost).example"
            let fixture = try makeFixture(id: 80_200 + index, host: host)
            _ = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            reads.value = 0
            for maintaining in [false, true] {
                guard case .available(let items, _) = await observer.listRecoveryRequests(
                    profileIdentifier: nil, maintaining: maintaining
                ) else { return XCTFail("Expected available recovery status") }
                XCTAssertEqual(items.count, index + 1)
                XCTAssertTrue(items.allSatisfy { $0.phase == .queued })
            }
            XCTAssertEqual(reads.value, 2)
            XCTAssertEqual(writes.value, 0)
        }
    }

    func testStatusAndAcknowledgmentReadTheProfileOnceAndRequireDurability() async throws {
        useSimulatedUptime()
        let fixture = try makeFixture(id: 80_121)
        let key = fixture.request.configurationKey
        let target = defaultProfileURL
        let reads = LockedTestValue(0)
        let unavailable = LockedTestValue(false)
        let store = removalStore { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in
                if url == target { reads.increment() }
                return read(url, limit)
            }
            let synchronize = io.synchronizePublishedFile
            io.synchronizePublishedFile = { url in
                if url == target, unavailable.value { throw Failure.injectedWrite }
                try synchronize(url)
            }
        }
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .worker), .pending)
        let completion = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .persisted)
        guard case .document(let owner) = fixture.ingress.responseOwner else { throw Failure.expectedValue }
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .document(owner)), .missing)
        unavailable.value = true
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .popup), .unavailable)
        unavailable.value = false
        reads.value = 0
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .worker), .ready)
        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(store.delivery.acknowledgeResponse(handle: handle, configurationKey: key, access: .popup), .persisted)
        XCTAssertEqual(reads.value, 2)
        _ = try responseJSON(store.delivery.prepareResponseDelivery(handle: handle, configurationKey: key, document: owner))
        XCTAssertEqual(reads.value, 3)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: handle, configurationKey: key, access: .worker), .missing)
        XCTAssertEqual((try storedProfile()["origins"] as? [String: Any])?.count, 0)
    }

    func testReleasePreservesManualSwitchAndBroadcastReplies() async throws {
        guard case .document(let owner) = testDocumentResponseOwner else { throw Failure.expectedValue }
        let access = NativeRequestContext.ResponseAccess.document(owner)
        let store = removalStore()
        let manual = try makeManualFixture(id: 80_130, enqueueAttempt: attempt(for: 80_130))
        let switchHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let key = manual.request.configurationKey
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: switchHandle, configurationKey: key, access: access), .pending)
        let switchResult = await bridge.completeImmediate(handle: switchHandle, resolution: .failure(.userRejected))
        XCTAssertEqual(switchResult, .persisted)
        XCTAssertEqual(store.delivery.confirmResponseStatus(handle: switchHandle, configurationKey: key, access: access), .ready)
        XCTAssertEqual(store.delivery.releaseResponse(handle: switchHandle, configurationKey: key, access: access), .ownershipLost)
        for (index, account) in [authorityTestAccount(), WalletAccountDescriptor(
            walletID: "solana-wallet", coin: .solana, normalizedAddress: String(repeating: "1", count: 32),
            derivationPath: "m/44'/501'/0'/0'"
        )].enumerated() {
            _ = try await grantAuthority(account, id: 80_131 + 2 * index)
            let broadcast = try await admittedBroadcast(account, id: 80_132 + 2 * index)
            let completion = await bridge.completeImmediate(handle: broadcast.handle, resolution: .failure(.userRejected))
            XCTAssertEqual(completion, .persisted)
            XCTAssertEqual(store.delivery.releaseResponse(handle: broadcast.handle, configurationKey: key, access: access), .ownershipLost)
            _ = try responseJSON(store.delivery.prepareResponseDelivery(handle: broadcast.handle, configurationKey: key, document: owner))
        }
    }

    func testResponseAcknowledgmentHidesListingButPreservesReplayAfterRestart() async throws {
        useSimulatedUptime()
        let fixture = try makeFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        XCTAssertEqual(
            try firstStoredState("completed")["acknowledged"] as? Bool,
            false
        )
        guard case .available(let initial) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected unacknowledged listing") }
        XCTAssertNotNil(initial[handle])

        clock.advance(to: clock.date.addingTimeInterval(60))
        let acknowledged = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(acknowledged, .persisted)
        XCTAssertEqual(
            try firstStoredState("completed")["acknowledged"] as? Bool,
            true
        )
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .available(let listed) = await observer.list(profileIdentifier: nil)
        else { return XCTFail("Expected acknowledged listing") }
        XCTAssertTrue(listed.isEmpty)
        let replay = try accepted(await observer.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(replay.handle, handle)
        XCTAssertEqual(replay.admissionKind, .replay)
        XCTAssertFalse(replay.approvalRequired)
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(recovered["result"] as? String, "0xsigned")
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let repeated = await failingWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(repeated, .persisted)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry - 60))
        guard case .missing = await observer.load(handle: handle) else {
            return XCTFail("Acknowledgment must not extend response expiry")
        }
    }

    func testUnacknowledgedResponsesDrainInBoundedOldestFirstBatches() async throws {
        var completed = [RequestHandle]()
        for id in 0..<40 {
            let fixture = try makeFixture(id: id)
            let handle = try accepted(await bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            let completion = await bridge.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(completion, .persisted)
            completed.append(handle)
        }
        var active = Set<RequestHandle>()
        for id in 1000..<(1000 + ExtensionBridge.maximumRequestsPerHost) {
            active.insert(try accepted(await bridge.enqueue(
                ingress: makeFixture(id: id).ingress,
                profileIdentifier: nil
            )).handle)
        }
        var acknowledged = [RequestHandle]()
        for _ in 0..<5 {
            let observer = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .available(let snapshots) = await observer.list(profileIdentifier: nil)
            else { return XCTFail("Expected recoverable response batch") }
            XCTAssertLessThanOrEqual(snapshots.count, ExtensionBridge.maximumRetainedRequests)
            XCTAssertTrue(active.isSubset(of: Set(snapshots.keys)))
            let responses = snapshots.values.filter {
                $0.phase == .responded
            }.sorted { $0.sequence < $1.sequence }
            for response in responses {
                let result = await observer.acknowledgeResponse(
                    handle: response.handle,
                    configurationKey: response.configurationKey, access: .worker
                )
                XCTAssertEqual(result, .persisted)
                acknowledged.append(response.handle)
            }
        }
        XCTAssertEqual(acknowledged, completed)
        guard case .available(let remaining) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected drained response listing") }
        XCTAssertEqual(Set(remaining.keys), active)
        for handle in completed {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                return XCTFail("Draining responses must retain replay data")
            }
            XCTAssertEqual(snapshot.phase, .responded)
        }
    }

    func testResponseAcknowledgmentRetriesFailedWritesAndVerifiesAmbiguousWrites() async throws {
        let fixture = try makeFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in throw Failure.injectedWrite }
            })
        let failed = await failingWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(failed, .retryablePersistenceFailure)
        guard case .available(let unacknowledged) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected failed acknowledgment to remain recoverable") }
        XCTAssertNotNil(unacknowledged[handle])

        let ambiguousWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try baseIO.replace(data, url)
                throw Failure.injectedWrite
            }
            }
        )
        let persisted = await ambiguousWriter.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(persisted, .persisted)
        guard case .available(let acknowledged) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected verified acknowledgment") }
        XCTAssertTrue(acknowledged.isEmpty)
    }

    func testAmbiguousCompletionRequiresExactBytesFromASafeBoundedRead() async throws {
        let callbackRootURL = rootURL!
        enum ReadBack: CaseIterable {
            case exact, stale, altered, missing, symbolicLink, unreadable
            case oversizedFile, oversizedData, emptyData
        }
        for mode in ReadBack.allCases {
            let profileIdentifier = UUID()
            let fixture = try makeFixture(id: 741)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress,
                profileIdentifier: profileIdentifier
            )).handle
            let targetURL = profileURL(profileIdentifier)
            let recovering = LockedTestValue(false)
            let recoveryReads = LockedTestValue(0)
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                    guard url == targetURL else {
                        return try baseIO.replace(data, url)
                    }
                    recovering.value = true
                    switch mode {
                    case .stale:
                        break
                    case .altered:
                        var profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                            from: data,
                            options: [],
                            format: nil
                        ) as? [String: Any])
                        var records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                        var state = try XCTUnwrap(records[0]["state"] as? [String: Any])
                        var completed = try XCTUnwrap(state["completed"] as? [String: Any])
                        completed["acknowledged"] = true
                        state["completed"] = completed
                        records[0]["state"] = state
                        profile["records"] = records
                        let altered = try PropertyListSerialization.data(
                            fromPropertyList: profile,
                            format: .binary,
                            options: 0
                        )
                        try baseIO.replace(altered, url)
                    case .missing:
                        try FileManager.default.removeItem(at: url)
                    case .symbolicLink:
                        let otherURL = callbackRootURL.appendingPathComponent("readback-target")
                        try data.write(to: otherURL, options: .atomic)
                        try FileManager.default.removeItem(at: url)
                        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: otherURL)
                    case .exact, .unreadable, .oversizedFile, .oversizedData, .emptyData:
                        try baseIO.replace(data, url)
                    }
                    throw Failure.injectedWrite
                }
                    io.readSnapshot = { url, maximumBytes in
                    if recovering.value, url == targetURL {
                        if mode == .oversizedFile { return .tooLarge }
                        let result = baseIO.readSnapshot(url, maximumBytes)
                        guard case .data = result else { return result }
                        recoveryReads.withValue { $0 += 1 }
                        switch mode {
                        case .unreadable:
                            return .unavailable
                        case .oversizedData:
                            return .data(Data(repeating: 0, count: ExtensionBridge.maximumRetainedBytes * 2))
                        case .emptyData:
                            return .data(Data())
                        default:
                            return result
                        }
                    }
                    return baseIO.readSnapshot(url, maximumBytes)
                }
                }
            )
            let result = await writer.completeImmediate(
                handle: handle,
                resolution: immediateResolution(for: fixture.request)
            )
            XCTAssertEqual(
                result,
                mode == .exact ? .persisted : .retryablePersistenceFailure,
                "Read-back mode: \(mode)"
            )
            if [.missing, .symbolicLink, .oversizedFile].contains(mode) {
                XCTAssertEqual(recoveryReads.value, 0, "Unsafe or unbounded data must not be read")
            }
        }
    }

    @MainActor
    func testResponseAcknowledgmentRequiresCompletedExactIdentity() async throws {
        let fixture = try makeTransactionFixture(id: 1)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let pending = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(pending, .retryablePersistenceFailure)
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let claimed = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(claimed, .retryablePersistenceFailure)
        let permit = try await reviewedExecution(claim)
        let prepared = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(prepared, .persisted)
        let broadcasting = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(broadcasting, .retryablePersistenceFailure)
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let wrongOrigin = await bridge.acknowledgeResponse(
            handle: handle,
            configurationKey: "https://other.example", access: .worker
        )
        XCTAssertEqual(wrongOrigin, .ownershipLost)
        let identities = [
            RequestHandle(id: 2, token: handle.token, profileIdentifier: nil),
            RequestHandle(id: handle.id, token: .init(value: UUID()), profileIdentifier: nil),
            RequestHandle(id: handle.id, token: handle.token, profileIdentifier: UUID()),
        ]
        for identity in identities {
            let result = await bridge.acknowledgeResponse(
                handle: identity,
                configurationKey: fixture.request.configurationKey, access: .worker
            )
            XCTAssertEqual(result, .ownershipLost)
        }
        guard case .available(let snapshots) = await bridge.list(profileIdentifier: nil)
        else { return XCTFail("Expected response after rejected acknowledgments") }
        XCTAssertNotNil(snapshots[handle])
    }

    func testResponseIdentityCommandsUseExactIdentityFields() throws {
        let token = UUID().uuidString.lowercased()
        for subject in ["acknowledgeResponse", "showApproval", "releaseResponse", "confirmResponse"] {
            let object: [String: Any] = [
                "id": 1,
                "workflowVersion": ExtensionBridge.workflowVersion,
                "subject": subject,
                "configurationKey": "https://wallet.example",
                "requestToken": token,
            ]
            let data = try JSONSerialization.data(withJSONObject: object)
            let request = try JSONDecoder().decode(InternalSafariRequest.self, from: data)
            let identity: InternalSafariRequest.ResponseIdentity
            switch request.command {
            case .page(.acknowledgeResponse(let value)):
                XCTAssertEqual(subject, "acknowledgeResponse")
                identity = value
            case .page(.showApproval(let value)):
                XCTAssertEqual(subject, "showApproval")
                identity = value
            case .page(.releaseResponse(let value)):
                XCTAssertEqual(subject, "releaseResponse")
                identity = value
            case .worker(.confirmResponse(let value)):
                XCTAssertEqual(subject, "confirmResponse")
                identity = value
            default:
                return XCTFail("Expected response identity command")
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(identity.configurationKey, "https://wallet.example")
            XCTAssertEqual(identity.token.rawValue, token)
            for field in ["id", "workflowVersion", "configurationKey", "requestToken"] {
                var missing = object
                missing.removeValue(forKey: field)
                XCTAssertThrowsError(try JSONDecoder().decode(
                    InternalSafariRequest.self,
                    from: JSONSerialization.data(withJSONObject: missing)
                ))
            }
            for field in ["revisions", "executionDeadline", "payload", "reviewToken"] {
                var extra = object
                extra[field] = 1
                XCTAssertThrowsError(try JSONDecoder().decode(
                    InternalSafariRequest.self,
                    from: JSONSerialization.data(withJSONObject: extra)
                ))
            }
        }
    }

    func testCompletedResponseRemainsReadableUntilExpiryOrEviction() async throws {
        let fixture = try makeFixture(id: 60)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let first = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        let repeated = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(first["result"] as? String, repeated["result"] as? String)
    }
}

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestMaintenanceTests: StoredRequestTestCase {
    func testObservationalReadsDoNotCreateFreshStorage() async throws {
        try FileManager.default.removeItem(at: rootURL)
        let handle = RequestHandle(id: 1, token: .init(value: UUID()), profileIdentifier: nil)
        let response = await bridge.responseStatus(handle: handle, configurationKey: "https://wallet.example", access: .worker)

        XCTAssertEqual(response, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.path))
    }

    func testObservationalReadsDoNotRecoverExpiredOrAbandonedRequests() async throws {
        let manual = try makeManualFixture(
            id: 950, enqueueAttempt: attempt(for: 950)
        )
        let manualHandle = try accepted(await bridge.enqueue(ingress: manual.ingress, profileIdentifier: nil)).handle
        let ordinary = try makeFixture(id: 951)
        let ordinaryHandle = try accepted(await bridge.enqueue(ingress: ordinary.ingress, profileIdentifier: nil)).handle
        guard case .claimed(let claim) = await bridge.claim(handle: ordinaryHandle) else {
            return XCTFail("Expected ordinary claim")
        }
        claim.releaseUnapproved()
        clock.setDate(manual.request.admissionDeadline.addingTimeInterval(1))
        let original = try Data(contentsOf: defaultProfileURL)
        let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted()
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized storage"); throw Failure.injectedWrite }
            }
        )
        let manualStatus = await observer.responseStatus(
            handle: manualHandle, configurationKey: manual.request.configurationKey, access: .worker
        )

        let ordinaryStatus = await observer.responseStatus(
            handle: ordinaryHandle, configurationKey: ordinary.request.configurationKey, access: .worker
        )
        XCTAssertEqual(manualStatus, .pending)
        XCTAssertEqual(ordinaryStatus, .pending)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted(), originalPaths)
    }

    func testAuthorityReconciliationDoesNotRecoverUnrelatedRequests() async throws {
        for interrupt in [false, true] {
            let id = interrupt ? 986 : 983
            let target = try makeFixture(id: id)
            let admission = try accepted(await bridge.enqueue(ingress: target.ingress, profileIdentifier: nil))
            let owner = storedRequestNativeOwner()
            if interrupt {
                let result = await bridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                )
                XCTAssertEqual(result, .persisted)
            }
            let expired = try makeFixture(id: id + 1, admissionDeadline: clock.date.addingTimeInterval(1))
            _ = try accepted(await bridge.enqueue(ingress: expired.ingress, profileIdentifier: nil))
            let abandoned = try makeFixture(id: id + 2)
            let abandonedHandle = try accepted(await bridge.enqueue(ingress: abandoned.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: abandonedHandle))
            claim.releaseUnapproved()
            clock.setDate(clock.date.addingTimeInterval(2))
            let recordsBefore = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
                .filter { ($0["id"] as? Int) == id + 1 || ($0["id"] as? Int) == id + 2 }
            XCTAssertEqual(recordsBefore.count, 2)

            if interrupt {
                let result = await bridge.interruptNativeApproval(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier
                )
                XCTAssertEqual(result, .interrupted)
            } else {
                let result = await bridge.completeImmediate(
                    handle: admission.handle, resolution: immediateResolution(for: target.request)
                )
                XCTAssertEqual(result, .persisted)
            }

            let recordsAfter = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
                .filter { ($0["id"] as? Int) == id + 1 || ($0["id"] as? Int) == id + 2 }
            XCTAssertEqual(recordsAfter as NSArray, recordsBefore as NSArray)
            XCTAssertTrue(FileManager.default.fileExists(atPath: operationLockURL(abandonedHandle).path))
        }
    }

    func testAuthorityReconciliationDoesNotRepairPermissionCorruption() async throws {
        for interrupt in [false, true] {
            let target = try makeFixture(id: interrupt ? 989 : 988)
            let admission = try accepted(await bridge.enqueue(ingress: target.ingress, profileIdentifier: nil))
            let owner = storedRequestNativeOwner()
            if interrupt {
                let result = await bridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                )
                XCTAssertEqual(result, .persisted)
            }
            try mutateStoredPermissions { $0[target.request.configurationKey] = "incompatible permissions" }
            let original = try Data(contentsOf: defaultProfileURL)
            let strict = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    io.replace = { _, _ in XCTFail("Authority reconciliation repaired storage"); throw Failure.injectedWrite }
                    io.synchronizePublishedFile = { _ in XCTFail("Authority reconciliation synchronized storage"); throw Failure.injectedWrite }
                })

            if interrupt {
                let result = await strict.interruptNativeApproval(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier
                )
                XCTAssertEqual(result, .retryablePersistenceFailure)
            } else {
                let result = await strict.completeImmediate(
                    handle: admission.handle, resolution: immediateResolution(for: target.request)
                )
                XCTAssertEqual(result, .retryablePersistenceFailure)
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        }
    }

    func testReadyStatusDoesNotSynchronizeOrAcknowledgeResponse() async throws {
        let fixture = try makeFixture(id: 952)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        let synchronizations = LockedTestValue(0)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in synchronizations.withValue { $0 += 1 }; throw Failure.injectedWrite }
            })
        let status = await observer.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)

        let wrongIdentity = await observer.responseStatus(handle: handle, configurationKey: "https://other.example", access: .worker)
        XCTAssertEqual(status, .ready)

        XCTAssertEqual(wrongIdentity, .missing)
        XCTAssertEqual(synchronizations.value, 0)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        guard case .unavailable = await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Delivery must still require its durability barrier") }
        XCTAssertEqual(synchronizations.value, 1)
    }

    func testObservationalReadsRejectMissingAndUnsafeExistingStoreLocks() async throws {
        let fixture = try makeFixture(id: 953)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let lockURL = rootURL.appendingPathComponent("bridge-v9.lock")
        try FileManager.default.removeItem(at: lockURL)
        let missingLock = await bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(missingLock, .unavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
        try FileManager.default.createSymbolicLink(at: lockURL, withDestinationURL: defaultProfileURL)
        let original = try Data(contentsOf: defaultProfileURL)

        let unsafeStatus = await bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(unsafeStatus, .unavailable)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
    }

    func testObservationalReadsPreserveFutureDatesAndExpiredCompletedResponses() async throws {
        useSimulatedUptime()
        let fixture = try makeManualFixture(
            id: 958, enqueueAttempt: attempt(for: 958)
        )
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let future = clock.date.addingTimeInterval(ExtensionBridge.responseExpiry)
        try mutateFirstStoredRecord { record in
            record["createdAt"] = future
            record["admissionCreatedAt"] = future
            record["approvalCutoff"] = future.addingTimeInterval(ExtensionBridge.requestTTL)
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var completed = try XCTUnwrap(state["completed"] as? [String: Any])
            completed["since"] = future
            state["completed"] = completed
            record["state"] = state
        }
        let original = try Data(contentsOf: defaultProfileURL)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation wrote storage"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized storage"); throw Failure.injectedWrite }
            }
        )
        for observedAt in [clock.date, future.addingTimeInterval(ExtensionBridge.responseExpiry + 1)] {
            clock.advance(to: observedAt)
            let status = await observer.responseStatus(
                handle: handle, configurationKey: fixture.request.configurationKey, access: .worker
            )
            XCTAssertEqual(status, .ready)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        }
        await bridge.performMaintenance(profileIdentifier: nil)
        let retired = await observer.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(retired, .missing)
    }

    @MainActor
    func testObservationalReadsDoNotRecoverOrSynchronizeBroadcastCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 959)
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        execution.permit.releaseLease()

        let original = try Data(contentsOf: defaultProfileURL)
        let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted()
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { _, _ in XCTFail("Observation recovered checkpoint"); throw Failure.injectedWrite }
                io.synchronizePublishedFile = { _ in XCTFail("Observation synchronized checkpoint"); throw Failure.injectedWrite }
            }
        )
        let response = await observer.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )

        XCTAssertEqual(response, .pending)

        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: rootURL.path).sorted(), originalPaths)
        await bridge.performMaintenance(profileIdentifier: nil)
        let recovered = await observer.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )
        XCTAssertEqual(recovered, .ready)
    }

    func testScopedMaintenanceRecoversOnlyItsProfile() async throws {
        let fixture = try makeFixture(id: 954)
        let profile = UUID()
        let first = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let second = try accepted(await bridge.enqueue(ingress: try profileFixture(fixture, profileIdentifier: profile).ingress, profileIdentifier: profile)).handle
        clock.setDate(fixture.request.admissionDeadline)
        let otherData = try Data(contentsOf: profileURL(profile))
        await bridge.performMaintenance(profileIdentifier: nil)
        let firstStatus = await bridge.responseStatus(handle: first, configurationKey: fixture.request.configurationKey, access: .worker)
        let secondStatus = await bridge.responseStatus(handle: second, configurationKey: fixture.request.configurationKey, access: .worker)
        XCTAssertEqual(firstStatus, .ready)
        XCTAssertEqual(secondStatus, .pending)
        XCTAssertEqual(try Data(contentsOf: profileURL(profile)), otherData)
    }

    #if os(macOS)
    func testObservationalReadsFailPromptlyUnderStoreLockContention() async throws {
        let fixture = try makeFixture(id: 955)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let original = try Data(contentsOf: defaultProfileURL)
        try await CrossProcessLockTestFixture.withHeldLock(
            at: rootURL.appendingPathComponent("bridge-v9.lock"),
            readyURL: rootURL.appendingPathComponent("observation-holder-ready")
        ) {
            let started = ContinuousClock.now
            let response = await self.bridge.responseStatus(handle: handle, configurationKey: fixture.request.configurationKey, access: .worker)

            XCTAssertEqual(response, .unavailable)
            XCTAssertLessThan(started.duration(to: .now), .milliseconds(500))
        }
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
    }
    #endif

    func testStoreLeavesUnrelatedFilesAndDirectoriesUntouched() async throws {
        var preservedFiles = [URL: Data]()
        for name in ["other-profiles", "other-locks"] {
            let directory = rootURL.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let url = directory.appendingPathComponent("unrelated.state")
            let data = Data("preserve unrelated state".utf8)
            try data.write(to: url)
            preservedFiles[url] = data
        }
        let unrelatedURL = rootURL.appendingPathComponent("unrelated.data")
        let unrelated = Data("preserve unrelated data".utf8)
        try unrelated.write(to: unrelatedURL)
        preservedFiles[unrelatedURL] = unrelated

        guard case .available(let initial) = await bridge.list(
            profileIdentifier: nil
        ) else { return XCTFail("Expected empty store") }
        XCTAssertTrue(initial.isEmpty)

        _ = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 81).ingress,
            profileIdentifier: nil
        ))
        let profile = try storedProfile()
        XCTAssertEqual(profile["schemaVersion"] as? Int, 10)
        _ = await bridge.list(profileIdentifier: nil)
        for (url, data) in preservedFiles {
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultProfileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL
            .appendingPathComponent("operation-locks-v10", isDirectory: true)
            .path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL
            .appendingPathComponent("bridge-v9.lock").path))
    }

    func testMaintenanceRemovesOrphanedWritesAndPreservesUnrelatedEntries() async throws {
        let profileDirectory = defaultProfileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        let temporaryName = ".profile-write-\(UUID().uuidString.lowercased()).tmp"
        var preservedFiles = [URL: Data]()
        var preservedLinks = [URL]()
        for directory in [rootURL!, profileDirectory] {
            for name in ["unrelated.state", ".profile-write-invalid.tmp", temporaryName + ".extra"] {
                let url = directory.appendingPathComponent(name)
                let data = Data("preserve".utf8)
                try data.write(to: url)
                preservedFiles[url] = data
            }
            let link = directory.appendingPathComponent(temporaryName)
            let target = directory.appendingPathComponent("unrelated.state")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            preservedLinks.append(link)
            let nested = directory.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            let child = nested.appendingPathComponent(temporaryName)
            let data = Data("preserve nested file".utf8)
            try data.write(to: child)
            preservedFiles[child] = data
        }

        for allProfiles in [true, false] {
            let orphans = [rootURL!, profileDirectory].map {
                $0.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
            }
            for url in orphans { try Data("interrupted snapshot".utf8).write(to: url) }
            if allProfiles {
                await bridge.performMaintenance()
            } else {
                await bridge.performMaintenance(profileIdentifier: nil)
            }
            for url in orphans { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
            for (url, data) in preservedFiles { XCTAssertEqual(try Data(contentsOf: url), data) }
            for url in preservedLinks {
                XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
            }
        }
    }

    func testOrdinaryStoreAccessLeavesOrphanedWritesForMaintenance() async throws {
        let fixture = try makeFixture(id: 82)
        let orphans = [rootURL!, defaultProfileURL.deletingLastPathComponent()].map {
            $0.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        }
        for url in orphans { try Data("interrupted snapshot".utf8).write(to: url) }

        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        guard case .snapshot = await bridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ), case .available = await bridge.list(profileIdentifier: nil),
           case .found = await bridge.load(handle: handle) else {
            return XCTFail("Expected available store")
        }
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        defer { claim.releaseUnapproved() }
        for url in orphans { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }

        await bridge.performMaintenance(profileIdentifier: nil)
        for url in orphans { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testFullMaintenanceRemovesRootOrphansWithoutProfiles() async throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try Data("interrupted snapshot".utf8).write(to: orphan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))

        await bridge.performMaintenance()

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))
    }

    func testFullMaintenanceAttemptsOrphanCleanupOnceAcrossProfiles() throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        let removalAttempts = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.removeItem = { url in
                    if url.resolvingSymlinksInPath().path == orphan.resolvingSymlinksInPath().path {
                        removalAttempts.withValue { $0 += 1 }
                        throw Failure.injectedWrite
                    }
                    try FileManager.default.removeItem(at: url)
                }
            }
        ))
        let identifiers: [UUID?] = [nil, UUID(), UUID()]
        for identifier in identifiers {
            guard case .snapshot = store.configurationSnapshot(
                configurationKey: "https://wallet.example", profileIdentifier: identifier
            ) else { return XCTFail("Expected initialized profile") }
        }
        try Data("interrupted snapshot".utf8).write(to: orphan)

        store.performMaintenance()

        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testOrphanedWriteCleanupFailureDoesNotBlockRecoveryAndRetriesAtNextMaintenance() throws {
        let orphan = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try Data("interrupted snapshot".utf8).write(to: orphan)
        let failRemoval = LockedTestValue(true)
        let removalAttempts = LockedTestValue(0)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                io.removeItem = { url in
                    if url.resolvingSymlinksInPath().path == orphan.resolvingSymlinksInPath().path {
                        removalAttempts.withValue { $0 += 1 }
                        if failRemoval.value { throw Failure.injectedWrite }
                    }
                    try FileManager.default.removeItem(at: url)
                }
            }
        ))
        store.performMaintenance(profileIdentifier: nil)
        guard case .available = store.list(profileIdentifier: nil) else {
            return XCTFail("Cleanup failure must not block recovery")
        }
        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        failRemoval.value = false
        guard case .available = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected available store")
        }
        XCTAssertEqual(removalAttempts.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        store.performMaintenance()
        XCTAssertEqual(removalAttempts.value, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testStoreExcludesBridgeRootFromBackup() async throws {
        var mutableRootURL = try XCTUnwrap(rootURL)
        var includedValues = URLResourceValues()
        includedValues.isExcludedFromBackup = false
        try mutableRootURL.setResourceValues(includedValues)
        XCTAssertEqual(
            try rootURL.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            ).isExcludedFromBackup,
            false
        )

        _ = await bridge.list(profileIdentifier: nil)

        let values = try rootURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testStoreRecreatesRootAndExcludesItFromBackupOnNextAccess() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        try FileManager.default.removeItem(at: rootURL)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected recreated store")
        }

        let recreatedRoot = URL(fileURLWithPath: rootURL.path, isDirectory: true)
        XCTAssertEqual(
            try recreatedRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: recreatedRoot.appendingPathComponent("bridge-v9.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().path))
    }

    func testProfilesAreIndependent() async throws {
        let fixture = try makeFixture(id: 30)
        let firstProfile = UUID()
        let secondProfile = UUID()
        let first = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: firstProfile).ingress,
            profileIdentifier: firstProfile
        )).handle
        let second = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: secondProfile).ingress,
            profileIdentifier: secondProfile
        )).handle
        XCTAssertNotEqual(first, second)
        let completion = await bridge.completeImmediate(
            handle: first,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .response = await bridge.prepareResponseDelivery(
            handle: first, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Expected first profile response") }
        guard case .pending = await bridge.prepareResponseDelivery(
            handle: second, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Expected second profile pending") }
    }

    func testMaintenanceRetainsAuthorityEpochAfterRequestsExpire() async throws {
        useSimulatedUptime()
        let inactiveProfile = UUID()
        let fixture = try makeFixture(id: 31)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let inactiveURL = profileURL(inactiveProfile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))

        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))
    }

    func testQueueAccessDoesNotSweepExpiredInactiveProfile() async throws {
        useSimulatedUptime()
        let inactiveProfile = UUID()
        let fixture = try makeFixture(id: 35)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        )).handle
        let completion = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        let inactiveURL = profileURL(inactiveProfile)
        let inactiveData = try Data(contentsOf: inactiveURL)
        let inactiveState = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: inactiveData)
        XCTAssertEqual(inactiveState.records.map(\.handle), [handle])
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        let pollingFixture = try makeFixture(id: 36)
        let pollingHandle = try accepted(await bridge.enqueue(
            ingress: pollingFixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)

        for _ in 0..<3 {
            guard case .found = await bridge.load(handle: pollingHandle) else {
                return XCTFail("Expected polled request")
            }
            guard case .pending = await bridge.prepareResponseDelivery(
                handle: pollingHandle, configurationKey: pollingFixture.request.configurationKey, document: testDocumentIdentity
            ) else { return XCTFail("Expected pending polled response") }
        }
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected current profile listing")
        }
        XCTAssertEqual(try Data(contentsOf: inactiveURL), inactiveData)
        await bridge.performMaintenance()
        let maintainedState = try PropertyListDecoder().decode(
            ExtensionRequestProfile.State.self, from: Data(contentsOf: inactiveURL)
        )
        XCTAssertTrue(maintainedState.records.isEmpty)
    }

    func testMaintenanceRetainsAlreadyEmptyAuthorityProfile() async throws {
        let inactiveProfile = UUID()
        let inactiveURL = profileURL(inactiveProfile)
        _ = try accepted(await bridge.enqueue(
            ingress: try profileFixture(makeFixture(id: 34), profileIdentifier: inactiveProfile).ingress,
            profileIdentifier: inactiveProfile
        ))
        var profile = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: inactiveURL),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        profile["records"] = [[String: Any]]()
        try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .binary,
            options: 0
        ).write(to: inactiveURL, options: .atomic)

        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))
    }

    func testUnavailableInactiveProfileDoesNotBlockCurrentProfile() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let inactiveProfile = UUID()
        let inactiveURL = profileURL(inactiveProfile)
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: inactiveURL, options: .atomic)
        let orphanHandle = RequestHandle(
            id: 32,
            token: .init(value: UUID()),
            profileIdentifier: inactiveProfile
        )
        let orphanLockURL = operationLockURL(orphanHandle)
        try Data().write(to: orphanLockURL)

        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected current profile despite corrupt inactive profile")
        }
        await bridge.performMaintenance()
        XCTAssertEqual(try Data(contentsOf: inactiveURL), corrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanLockURL.path))
    }

    func testMaintenanceCleansAllEligibleProfilesAndPreservesHeldClaims() async throws {
        useSimulatedUptime()
        var heldClaims = [ExtensionBridge.ApprovalClaim]()
        defer { heldClaims.forEach { $0.releaseUnapproved() } }
        var heldURLs = [URL]()
        var expiredURLs = [URL]()
        for index in 0..<6 {
            let identifier = UUID()
            let fixture = try makeFixture(id: 200 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: identifier).ingress, profileIdentifier: identifier
            )).handle
            if index < 2 {
                heldClaims.append(try approvalClaim(await bridge.claim(handle: handle)))
                heldURLs.append(profileURL(identifier))
            } else {
                let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
                XCTAssertEqual(completed, .persisted)
                expiredURLs.append(profileURL(identifier))
            }
        }
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        await bridge.performMaintenance()
        XCTAssertTrue(heldURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(expiredURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        for url in expiredURLs {
            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
            XCTAssertEqual((profile["records"] as? [Any])?.count, 0)
            XCTAssertNotNil(profile["authorityEpoch"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultProfileURL.deletingLastPathComponent().appendingPathComponent("sweep.cursor").path))
    }

    func testMaintenanceLeavesUnrelatedOrphanOperationLock() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let handle = RequestHandle(
            id: 33,
            token: .init(value: UUID()),
            profileIdentifier: UUID()
        )
        let lockURL = operationLockURL(handle)
        try Data().write(to: lockURL)

        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path))
    }

    func testMaintenanceDoesNotFollowProfileSymlinks() async throws {
        guard case .available = await bridge.list(profileIdentifier: nil) else {
            return XCTFail("Expected initialized store")
        }
        let inactiveURL = profileURL(UUID())
        let targetURL = rootURL.appendingPathComponent("profile-target")
        let targetData = Data("outside".utf8)
        try targetData.write(to: targetURL)
        try FileManager.default.createSymbolicLink(
            at: inactiveURL,
            withDestinationURL: targetURL
        )

        await bridge.performMaintenance()
        XCTAssertEqual(try Data(contentsOf: targetURL), targetData)
        XCTAssertNotNil(
            try? FileManager.default.destinationOfSymbolicLink(atPath: inactiveURL.path)
        )
    }

    #if os(macOS)
    func testMaintenanceStopsAtStoreLockContention() async throws {
        useSimulatedUptime()
        let profileIdentifier = UUID()
        let fixture = try makeFixture(id: 81)
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress, profileIdentifier: profileIdentifier
        )).handle
        let completed = await bridge.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completed, .persisted)
        let url = profileURL(profileIdentifier)
        let original = try Data(contentsOf: url)
        clock.advance(to: clock.date.addingTimeInterval(ExtensionBridge.responseExpiry))
        try await CrossProcessLockTestFixture.withHeldLock(
            at: rootURL.appendingPathComponent("bridge-v9.lock"),
            readyURL: rootURL.appendingPathComponent("holder-ready")
        ) {
            await self.bridge.performMaintenance()
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        await bridge.performMaintenance()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
        XCTAssertEqual((profile["records"] as? [Any])?.count, 0)
    }

    @MainActor
    func testSeparateProcessStoreLockFencesAccess() async throws {
        let fixture = try makeFixture(id: 80)
        let readyURL = rootURL.appendingPathComponent("holder-ready")
        let lockURL = rootURL.appendingPathComponent("bridge-v9.lock")
        let temporaryURL = rootURL.appendingPathComponent(".profile-write-\(UUID().uuidString.lowercased()).tmp")
        try await CrossProcessLockTestFixture.withHeldLock(
            at: lockURL,
            readyURL: readyURL
        ) {
            try Data("active write".utf8).write(to: temporaryURL)
            guard case .unavailable = await self.bridge.enqueue(
                ingress: fixture.ingress,
                profileIdentifier: nil
            ) else { throw Failure.expectedValue }
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
            await self.bridge.performMaintenance()
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
            await self.bridge.performMaintenance(profileIdentifier: nil)
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
        }
        _ = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryURL.path))
        await bridge.performMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryURL.path))
    }
    #endif
}

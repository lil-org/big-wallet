import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestDurabilityTests: StoredRequestTestCase {
    func testCompletionReadFailureIsRetryableWithoutLosingOwnership() async throws {
        let fixture = try makeFixture(id: 742)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        )).handle
        let unavailable = LockedTestValue(true)
        let writer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.readSnapshot = { url, maximumBytes in
            if unavailable.value { return .unavailable }
            return baseIO.readSnapshot(url, maximumBytes)
        }
            })

        let failed = await writer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(failed, .retryablePersistenceFailure)
        unavailable.value = false
        let retried = await writer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(retried, .persisted)
    }

    func testContainerStoreSynchronizesEveryCreatedAncestorAndRetriesResponseBarrier() async throws {
        let container = rootURL.standardizedFileURL
        let library = container.appendingPathComponent("Library", isDirectory: true)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        let storeRoot = support.appendingPathComponent("BigWalletExtensionBridge", isDirectory: true)
        let profiles = storeRoot.appendingPathComponent("profiles-v10", isDirectory: true)
        let expectedPaths = [profiles, storeRoot, support, library, container].map(\.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path))

        var operations = DurableProfilePersistence.Operations.live
        let openDirectory = operations.files.directories.openDirectory
        let openDirectoryAt = operations.files.directories.openDirectoryAt
        let syncDirectory = operations.syncDirectory
        let directoryPaths = LockedTestValue([Int32: String]())
        let synchronizedPaths = LockedTestValue([String]())
        let failBoundarySynchronization = LockedTestValue(false)
        operations.files.directories.openDirectory = { path in
            XCTAssertEqual(path, container.path)
            let descriptor = try openDirectory(path)
            directoryPaths.withValue { $0[descriptor] = path }
            return descriptor
        }
        operations.files.directories.openDirectoryAt = { parent, name in
            let descriptor = try openDirectoryAt(parent, name)
            let parentPath = try XCTUnwrap(directoryPaths.value[parent])
            let path = URL(fileURLWithPath: parentPath).appendingPathComponent(name).path
            directoryPaths.withValue { $0[descriptor] = path }
            return descriptor
        }
        operations.syncDirectory = { descriptor in
            let path = try XCTUnwrap(directoryPaths.value[descriptor])
            synchronizedPaths.withValue { $0.append(path) }
            if failBoundarySynchronization.value, path == container.path {
                throw Failure.injectedWrite
            }
            try syncDirectory(descriptor)
        }
        let store = ExtensionRequestFileStore(
            containerURL: container,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                fileIO: ExtensionRequestStoreFiles.IO(
                    persistence: DurableProfilePersistence(directoryBoundary: container, operations: operations)
                ))
        )
        let template = try makeFixture(id: 982)
        guard case .snapshot(let snapshot) = store.configurationSnapshot(configurationKey: template.request.configurationKey, profileIdentifier: nil) else { return XCTFail("Expected container authority") }
        XCTAssertNotNil(snapshot.version.ethereumNonceEpoch)
        let ledgerPaths = [storeRoot, support, library, container].map(\.path)
        let bootstrapSynchronizations = synchronizedPaths.value
        let expectedBootstrap = ledgerPaths + expectedPaths
        guard bootstrapSynchronizations.starts(with: expectedBootstrap) else {
            return XCTFail("Container bootstrap did not synchronize every created ancestor")
        }
        let additionalLedgerSynchronizations = Array(bootstrapSynchronizations.dropFirst(expectedBootstrap.count))
        guard !additionalLedgerSynchronizations.isEmpty,
              additionalLedgerSynchronizations.count.isMultiple(of: ledgerPaths.count) else {
            return XCTFail("Nonce journal publication omitted a container ancestor synchronization")
        }
        for offset in stride(from: 0, to: additionalLedgerSynchronizations.count, by: ledgerPaths.count) {
            XCTAssertEqual(Array(additionalLedgerSynchronizations[offset..<(offset + ledgerPaths.count)]), ledgerPaths)
        }
        synchronizedPaths.withValue { $0.removeAll() }
        var raw = template.ingress.canonicalPayload.json
        raw["authority"] = snapshot.version.json
        let fixture = try authorityFixture(raw)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)

        let expectedResponse = response(for: fixture.request)
        let completion = await ExtensionBridge(store: store).completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .persisted)
        synchronizedPaths.withValue { $0.removeAll() }
        failBoundarySynchronization.value = true
        guard case .unavailable = store.delivery.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Response reads must synchronize through the container boundary") }
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)

        synchronizedPaths.withValue { $0.removeAll() }
        failBoundarySynchronization.value = false
        let recovered = try responseJSON(store.delivery.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(recovered as NSDictionary, expectedResponse.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(synchronizedPaths.value, expectedPaths)
    }

    func testAmbiguousAdmissionReplayRequiresPublishedFileSynchronization() async throws {
        let fixture = try makeFixture(id: 983)
        try await assertAdmissionRetryRequiresSynchronization(
            original: fixture,
            retry: fixture,
            admissionKind: .replay
        )
    }

    func testAmbiguousManualAdmissionCoalescingRequiresPublishedFileSynchronization() async throws {
        let original = try makeManualFixture(
            id: 984,
            enqueueAttempt: attempt(for: 984)
        )
        let retry = try makeManualFixture(
            id: 985,
            enqueueAttempt: attempt(for: 985)
        )
        try await assertAdmissionRetryRequiresSynchronization(
            original: original,
            retry: retry,
            admissionKind: .coalesced
        )
    }

    func testAmbiguousCompletionAndResponseReadRequirePublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 974)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let expected = response(for: fixture.request)
        let failSynchronization = LockedTestValue(true)
        let synchronizedURLs = LockedTestValue([URL]())
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizedURLs.withValue { $0.append(url) }
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )

        let completion = await observer.completeImmediate(handle: handle, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(completion, .retryablePersistenceFailure)
        XCTAssertEqual(try firstStoredState("completed")["acknowledged"] as? Bool, false)
        XCTAssertEqual(synchronizedURLs.value, [defaultProfileURL])
        guard case .unavailable = await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ) else { return XCTFail("Visible response bytes must not bypass failed synchronization") }
        XCTAssertEqual(synchronizedURLs.value.count, 2)

        failSynchronization.value = false
        let recovered = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(recovered as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual(synchronizedURLs.value.count, 3)
    }

    @MainActor
    func testRepeatedExecutionCommitSynchronizesWithoutRepeatingPublication()
        async throws {
        for (index, checkpointsBroadcast) in [false, true].enumerated() {
            let profileIdentifier = UUID()
            let fixture = try makeTransactionFixture(id: 975 + index)
            let handle = try accepted(await bridge.enqueue(
                ingress: try profileFixture(fixture, profileIdentifier: profileIdentifier).ingress,
                profileIdentifier: profileIdentifier
            )).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let permit = try await reviewedExecution(claim)
            defer { permit.releaseLease() }
            let expected = checkpointsBroadcast
                ? permit.recoveryResponse
                : permit.response
            let failSynchronization = LockedTestValue(true)
            let synchronizationAttempts = LockedTestValue(0)
            let publications = LockedTestValue(0)
            let nonceWrites = LockedTestValue(0)
            let nonceSynchronizations = LockedTestValue(0)
            let expectedProfileURL = profileURL(profileIdentifier)
            let reservationsURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
            let digestURL = reservationsURL.deletingPathExtension().appendingPathExtension("sha256")
            let witnessURL = reservationsURL.deletingPathExtension().appendingPathExtension("used")
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                        if url == digestURL || url == witnessURL { return try baseIO.replace(data, url) }
                        if url == reservationsURL {
                            nonceWrites.withValue { $0 += 1 }
                            return try baseIO.replace(data, url)
                        }
                        XCTAssertEqual(url, expectedProfileURL)
                        publications.withValue { $0 += 1 }
                        try data.write(to: url, options: .atomic)
                        throw Failure.injectedWrite
                    }
                    io.synchronizePublishedFile = { url in
                        if url == reservationsURL {
                            nonceSynchronizations.withValue { $0 += 1 }
                            return try baseIO.synchronizePublishedFile(url)
                        }
                        XCTAssertEqual(url, expectedProfileURL)
                        synchronizationAttempts.withValue { $0 += 1 }
                        if failSynchronization.value { throw Failure.injectedWrite }
                        try baseIO.synchronizePublishedFile(url)
                    }
                }
            )
            func commit() async -> ExtensionBridge.StoreMutationResult {
                if checkpointsBroadcast {
                    return await prepareReviewedBroadcast(permit, in: writer)
                }
                return await completeReviewedExecution(permit, in: writer)
            }

            let first = await commit()
            XCTAssertEqual(first, .retryablePersistenceFailure)
            let repeated = await commit()
            XCTAssertEqual(repeated, .retryablePersistenceFailure)
            XCTAssertEqual(synchronizationAttempts.value, 1)
            XCTAssertEqual(nonceWrites.value, 0)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertEqual(try competingLock.tryAcquireExisting(), !checkpointsBroadcast)
            competingLock.release()

            failSynchronization.value = false
            let retried = await commit()
            XCTAssertEqual(retried, .persisted)
            XCTAssertEqual(synchronizationAttempts.value, 2)
            XCTAssertEqual(publications.value, 1)
            XCTAssertEqual(nonceWrites.value, checkpointsBroadcast ? 1 : 0)
            if checkpointsBroadcast {
                clock.setDate(clock.date.addingTimeInterval(1))
                let confirmed = await commit()
                XCTAssertEqual(confirmed, .persisted)
                XCTAssertEqual(synchronizationAttempts.value, 3)
                XCTAssertEqual(nonceSynchronizations.value, 1)
                XCTAssertEqual(publications.value, 1)
                XCTAssertEqual(nonceWrites.value, 1)
            } else {
                XCTAssertTrue(try competingLock.tryAcquireExisting())
                competingLock.release()
            }
            permit.releaseLease()
            let recovered = try responseJSON(await bridge.prepareResponseDelivery(
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
            ))
            XCTAssertEqual(recovered as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        }
    }

    func testAmbiguousAndRepeatedAcknowledgmentRequirePublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 977)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let completed = await bridge.completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completed, .persisted)
        let failSynchronization = LockedTestValue(true)
        let synchronizationAttempts = LockedTestValue(0)
        let writer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizationAttempts.withValue { $0 += 1 }
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        let first = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(first, .retryablePersistenceFailure)
        XCTAssertEqual(try firstStoredState("completed")["acknowledged"] as? Bool, true)
        let repeated = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(repeated, .retryablePersistenceFailure)
        XCTAssertEqual(synchronizationAttempts.value, 2)

        failSynchronization.value = false
        let retried = await writer.acknowledgeResponse(
            handle: handle,
            configurationKey: fixture.request.configurationKey, access: .worker
        )
        XCTAssertEqual(retried, .persisted)
        XCTAssertEqual(synchronizationAttempts.value, 3)
        guard case .available(let listed) = await writer.list(profileIdentifier: nil) else {
            return XCTFail("Expected synchronized acknowledgment to remain readable")
        }
        XCTAssertTrue(listed.isEmpty)
    }

    @MainActor
    func testFailedUnrelatedProfileMutationPreservesBroadcastRecovery()
        async throws {
        let fixture = try makeTransactionFixture(id: 978)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        let other = try makeFixture(id: 979)
        let otherHandle = try accepted(await bridge.enqueue(
            ingress: other.ingress,
            profileIdentifier: nil
        )).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let permit = try await reviewedExecution(claim)
        defer { permit.releaseLease() }
        let recovery = permit.recoveryResponse
        let prepared = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(prepared, .persisted)
        let failingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { data, url in
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { _ in throw Failure.injectedWrite }
            })
        let rejected = await failingWriter.reject(handle: otherHandle)
        XCTAssertEqual(rejected, .retryablePersistenceFailure)
        let repeatedCheckpoint = await prepareReviewedBroadcast(permit, in: failingWriter)
        XCTAssertEqual(repeatedCheckpoint, .retryablePersistenceFailure)

        permit.releaseLease()
        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        let recovered = try responseJSON(await restarted.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(recovered as NSDictionary, recovery.json(messages: .testingEnglish) as NSDictionary)
        let otherResponse = try responseJSON(await restarted.prepareResponseDelivery(
            handle: otherHandle, configurationKey: other.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((otherResponse["error"] as? [String: Any])?["code"] as? Int, 4001)
    }

    @MainActor
    func testBroadcastIsNotSentWhenCheckpointPublicationCannotBeSynchronized() async throws {
        let fixture = try makeTransactionFixture(id: 980)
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
        let expectedProfileURL = profileURL(handle.profileIdentifier)
        let synchronizationAttempts = LockedTestValue(0)
        let synchronize: @Sendable (URL) throws -> Void = { _ in
            synchronizationAttempts.withValue { $0 += 1 }
            throw Failure.injectedWrite
        }
        let writer = makeBridge(clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                    guard url == expectedProfileURL else { return try baseIO.replace(data, url) }
                    try data.write(to: url, options: .atomic)
                    try synchronize(url)
                }
                io.synchronizePublishedFile = { url in
                    if url == expectedProfileURL { try synchronize(url) }
                    else { try baseIO.synchronizePublishedFile(url) }
                }
            })
        let processor = StorageExecutionProcessor(broadcasts: true)
        let sender = StorageBroadcastSender()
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
        XCTAssertEqual(synchronizationAttempts.value, 1)
        XCTAssertEqual(processor.calls, 1)
        XCTAssertEqual(sender.calls, 0)
        let recovered = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        let expected = notSubmittedResponse(for: fixture.request).json(messages: .testingEnglish)
        XCTAssertEqual(recovered as NSDictionary, expected as NSDictionary)
    }

    func testRepeatedNativeReceiptRequiresPublishedFileSynchronization()
        async throws {
        let fixture = try makeFixture(id: 981)
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let owner = storedRequestNativeOwner()
        let receipt = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(receipt, .persisted)
        let failSynchronization = LockedTestValue(true)
        let observer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { _, _ in XCTFail("An exact native retry must not rewrite the profile") }
                io.synchronizePublishedFile = { url in
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        for expected in [ExtensionBridge.StoreMutationResult.retryablePersistenceFailure, .persisted] {
            let repeatedReceipt = await observer.recordNativeDeliveryReceipt(
                handle: admission.handle,
                nativeDeliveryNonce: admission.nativeDeliveryNonce,
                owner: owner
            )
            XCTAssertEqual(repeatedReceipt, expected)
            failSynchronization.value = false
        }
    }

    private func assertAdmissionRetryRequiresSynchronization(
        original: Fixture,
        retry: Fixture,
        admissionKind: ExtensionBridge.AdmissionKind,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let callbackProfileURL = defaultProfileURL
        let writes = LockedTestValue(0)
        let synchronizationAttempts = LockedTestValue(0)
        let failSynchronization = LockedTestValue(true)
        let writer = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                writes.withValue { $0 += 1 }
                try data.write(to: url, options: .atomic)
                throw Failure.injectedWrite
            }
                io.synchronizePublishedFile = { url in
                synchronizationAttempts.withValue { $0 += 1 }
                XCTAssertEqual(url, callbackProfileURL, file: file, line: line)
                if failSynchronization.value { throw Failure.injectedWrite }
                try baseIO.synchronizePublishedFile(url)
            }
            }
        )
        guard case .unavailable = await writer.enqueue(
            ingress: original.ingress,
            profileIdentifier: nil
        ) else { return XCTFail("Initial admission must require synchronization", file: file, line: line) }
        let originalData = try Data(contentsOf: defaultProfileURL)
        guard case .available(let snapshots) = await writer.list(profileIdentifier: nil),
              snapshots.count == 1,
              let entry = snapshots.values.first,
              case .found(let snapshot) = await writer.load(handle: entry.handle) else {
            return XCTFail("Expected one visible admission", file: file, line: line)
        }

        for _ in 0..<2 {
            guard case .unavailable = await writer.enqueue(
                ingress: retry.ingress,
                profileIdentifier: nil
            ) else { return XCTFail("Admission retries must require synchronization", file: file, line: line) }
        }
        XCTAssertEqual(synchronizationAttempts.value, 3, file: file, line: line)
        failSynchronization.value = false
        let recovered = try accepted(await writer.enqueue(
            ingress: retry.ingress,
            profileIdentifier: nil
        ), file: file, line: line)
        XCTAssertEqual(recovered.admissionKind, admissionKind, file: file, line: line)
        XCTAssertEqual(recovered.handle, snapshot.handle, file: file, line: line)
        XCTAssertEqual(recovered.nativeDeliveryNonce, snapshot.nativeDeliveryNonce, file: file, line: line)
        XCTAssertEqual(recovered.revisions, original.ingress.authority.revisions, file: file, line: line)
        XCTAssertTrue(recovered.approvalRequired, file: file, line: line)
        XCTAssertEqual(synchronizationAttempts.value, 4, file: file, line: line)
        XCTAssertEqual(writes.value, 1, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalData, file: file, line: line)
    }
}

import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestClaimTests: StoredRequestTestCase {
    func testDroppedClaimReturnsToPendingAndCanBeClaimedAgain() async throws {
        let fixture = try makeFixture(id: 40)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        var claim: ExtensionBridge.ApprovalClaim? = try approvalClaim(
            await bridge.claim(handle: handle)
        )
        guard case .found(let claimed) = await bridge.load(handle: handle) else {
            return XCTFail("Expected claimed snapshot")
        }
        XCTAssertEqual(claimed.phase, .approving)
        claim?.releaseUnapproved()
        claim = nil

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected recovered snapshot")
        }
        XCTAssertEqual(recovered.phase, .queued)
        _ = try approvalClaim(await observer.claim(handle: handle))
    }

    func testDroppedClaimsKeepTheirOperationLocksUntilRecoveryIsPublished() async throws {
        var claims = [ExtensionBridge.ApprovalClaim]()
        for id in 41...42 {
            let fixture = try makeFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            claims.append(try approvalClaim(await bridge.claim(handle: handle)))
        }
        claims.forEach { $0.releaseUnapproved() }
        let target = defaultProfileURL
        let original = try Data(contentsOf: target)
        let writes = LockedTestValue(0)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                if url == target, writes.increment() == 1 { throw Failure.injectedWrite }
                try replace(data, url)
            }
        })

        guard case .unavailable = await observer.list(profileIdentifier: nil) else {
            return XCTFail("Unpublished recovery must not expose queued requests")
        }
        XCTAssertEqual(writes.value, 1)
        XCTAssertEqual(try Data(contentsOf: target), original)
        for claim in claims {
            XCTAssertTrue(FileManager.default.fileExists(atPath: operationLockURL(claim.handle).path))
        }

        guard case .available(let recovered) = await observer.list(profileIdentifier: nil) else {
            return XCTFail("Expected recovery to retry the failed publication")
        }
        XCTAssertEqual(writes.value, 2)
        for claim in claims {
            XCTAssertEqual(recovered[claim.handle]?.phase, .queued)
            XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(claim.handle).path))
        }
    }

    func testDroppedClaimAfterDeadlineBecomesRetainedRejection() async throws {
        let fixture = try makeFixture(id: 93)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        var claim: ExtensionBridge.ApprovalClaim? = try approvalClaim(
            await bridge.claim(handle: handle)
        )
        clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
        claim?.releaseUnapproved()
        claim = nil

        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let recovered) = await observer.load(handle: handle) else {
            return XCTFail("Expected recovered rejection")
        }
        XCTAssertEqual(recovered.phase, .responded)
        let response = try responseJSON(await observer.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4001)
    }

    func testAbandonRestoresClaimedAndAdoptedRequestsAndRetainsExpiredRejections() async throws {
        for (operationIndex, adopted) in [false, true].enumerated() {
            for (expiryIndex, expires) in [false, true].enumerated() {
                let fixture = try makeFixture(id: 950 + operationIndex * 2 + expiryIndex)
                let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                let claim = try approvalClaim(await bridge.claim(handle: handle))
                if adopted { XCTAssertTrue(claim.adoptForExecution()) }
                if expires { clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL)) }
                let result = await bridge.abandon(claim: claim)
                XCTAssertEqual(result, .persisted)
                XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
                guard case .found(let abandoned) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected retained request")
                }
                XCTAssertEqual(abandoned.phase, expires ? .responded : .queued)
                if expires {
                    let response = try responseJSON(await bridge.prepareResponseDelivery(
                        handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                    ))
                    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4001)
                } else {
                    let reclaimed = try approvalClaim(await bridge.claim(handle: handle))
                    let secondAbandon = await bridge.abandon(claim: reclaimed)
                    XCTAssertEqual(secondAbandon, .persisted)
                }
            }
        }
    }

    func testFailedAbandonRelinquishesOwnershipAndRecoversWithoutReusingClaim() async throws {
        for (nativeIndex, native) in [false, true].enumerated() {
            for (operationIndex, adopted) in [false, true].enumerated() {
                for (failureIndex, persistsBeforeFailure) in [false, true].enumerated() {
                    let fixture = try makeFixture(id: 960 + nativeIndex * 4 + operationIndex * 2 + failureIndex, name: "requestAccounts")
                    let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
                    let claim: ExtensionBridge.ApprovalClaim
                    if native {
                        let delivered = try await recordNativeDelivery(handle: handle)
                        XCTAssertEqual(delivered, .persisted)
                        guard case .claimed(let value) = await claimDeliveredNativeExecution(
                            in: bridge, handle: handle, approvedAt: clock.date
                        ) else { return XCTFail("Expected native claim") }
                        claim = value
                    } else {
                        claim = try approvalClaim(await bridge.claim(handle: handle))
                    }
                    if adopted { XCTAssertTrue(claim.adoptForExecution()) }
                    let writes = LockedTestValue(0)
                    let failingWriter = makeBridge(clock: { [clock = clock!] in clock.date },
                        configureIO: { io in
                            let baseIO = io
                            io.replace = { data, url in
                        writes.withValue { $0 += 1 }
                        if persistsBeforeFailure { try baseIO.replace(data, url) }
                        throw Failure.injectedWrite
                    }
                        })
                    let result = await failingWriter.abandon(claim: claim)
                    XCTAssertEqual(result, .retryablePersistenceFailure)
                    let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                    XCTAssertTrue(try competingLock.tryAcquireExisting())
                    competingLock.release()
                    let repeated = await failingWriter.abandon(claim: claim)
                    XCTAssertEqual(repeated, .ownershipLost)
                    XCTAssertEqual(writes.value, 1)
                    XCTAssertFalse(claim.adoptForExecution())
                    let observer = makeBridge(clock: { [clock = clock!] in clock.date })
                    guard case .found(let recovered) = await observer.load(handle: handle) else {
                        return XCTFail("A fresh observer must recover the persisted phase")
                    }
                    XCTAssertEqual(recovered.phase, native ? .responded : .queued)
                    if native {
                        let response = try responseJSON(await observer.prepareResponseDelivery(
                            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                        ))
                        XCTAssertEqual(NSDictionary(dictionary: response), NSDictionary(dictionary: ResponseToExtension(
                            for: fixture.request, payload: .error(.approvalInterrupted)
                        ).json(messages: .testingEnglish)))
                    } else {
                        let fresh = try approvalClaim(await observer.claim(handle: handle))
                        XCTAssertTrue(fresh.adoptForExecution())
                        let abandoned = await observer.abandon(claim: fresh)
                        XCTAssertEqual(abandoned, .persisted)
                        let rejected = await observer.reject(handle: handle)
                        XCTAssertEqual(rejected, .persisted)
                    }
                }
            }
        }
    }

    func testClaimCanBeAdoptedOnlyOnceAcrossCopies() async throws {
        let fixture = try makeFixture(id: 41)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copy = claim
        XCTAssertTrue(claim.adoptForExecution())
        XCTAssertFalse(copy.adoptForExecution())
        let abandoned = await bridge.abandon(claim: claim)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testAuthorizationRequiresAdoptionWithoutConsumingValidConsent() async throws {
        let fixture = try makeTransactionFixture(id: 60_049)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let approval = try reviewedApproval(claim)
        let unadopted = await bridge.authorize(claim: claim, approval: approval)
        XCTAssertEqual(unadopted, .ownershipLost)
        XCTAssertTrue(claim.adoptForExecution())
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval) else {
            return XCTFail("Invalid candidates must leave the valid consent usable")
        }
        let abandoned = await bridge.abandon(permit: permit)
        XCTAssertEqual(abandoned, .persisted)
    }

    @MainActor
    func testAuthorizeRejectsDifferentRequestWithoutConsumingEitherConsentOrClaim() async throws {
        let first = try makeTransactionFixture(id: 60_050)
        let second = try makeTransactionFixture(id: 60_051)
        let firstHandle = try accepted(await bridge.enqueue(ingress: first.ingress, profileIdentifier: nil)).handle
        let secondHandle = try accepted(await bridge.enqueue(ingress: second.ingress, profileIdentifier: nil)).handle
        let firstClaim = try approvalClaim(await bridge.claim(handle: firstHandle))
        let secondClaim = try approvalClaim(await bridge.claim(handle: secondHandle))
        XCTAssertTrue(firstClaim.adoptForExecution())
        XCTAssertTrue(secondClaim.adoptForExecution())
        let firstApproval = try reviewedApproval(firstClaim)
        let secondApproval = try reviewedApproval(secondClaim, automaticNonce: "0x1")
        let mismatched = await bridge.authorize(claim: firstClaim, approval: secondApproval)
        XCTAssertEqual(mismatched, .ownershipLost)
        guard case .authorized(let firstPermit) = await bridge.authorize(claim: firstClaim, approval: firstApproval),
              case .authorized(let secondPermit) = await bridge.authorize(claim: secondClaim, approval: secondApproval) else {
            return XCTFail("A mismatched candidate must leave both rightful authorizations usable")
        }
        let firstAbandoned = await bridge.abandon(permit: firstPermit)
        let secondAbandoned = await bridge.abandon(permit: secondPermit)
        XCTAssertEqual(firstAbandoned, .persisted)
        XCTAssertEqual(secondAbandoned, .persisted)
    }

    @MainActor
    func testUnapprovedClaimsCannotCompleteSigningOrGrantResults() async throws {
        for (index, signing) in [false, true].enumerated() {
            let fixture = signing
                ? try makeTransactionFixture(id: 76_000 + index, host: "signing-boundary.example")
                : try makeFixture(id: 76_000 + index, name: "requestAccounts", host: "grant-boundary.example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            for resolution in [ImmediateResolution.existingEthereumAccounts, .ethereumRecoveredAddress("0xsigned"), .ethereumChain("0x1")] {
                let result = await bridge.complete(claim: claim, resolution: resolution)
                XCTAssertEqual(result, .ownershipLost)
                let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertFalse(try competingLock.tryAcquireExisting())
                competingLock.release()
            }
            let authority = try await removalSnapshot(host: signing ? "signing-boundary.example" : "grant-boundary.example")
            if !signing { XCTAssertNil(authority.ethereumAccount) }
            let abandoned = await bridge.abandon(claim: claim)
            XCTAssertEqual(abandoned, .persisted)
        }
    }

    @MainActor
    func testInvalidCompletionPreservesUnapprovedClaimForValidRetry() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL)
        ))
        let fixture = try makeTransactionFixture(id: 76_002, host: "direct-completion-boundary.example")
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(store.execution.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        for resolution in [ImmediateResolution.existingEthereumAccounts, .ethereumRecoveredAddress("0xsigned"), .ethereumChain("0x1")] {
            let completion = await ExtensionBridge(store: store).complete(claim: claim, resolution: resolution)
            XCTAssertEqual(completion, .ownershipLost)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertFalse(try competingLock.tryAcquireExisting())
            competingLock.release()
        }
        let completion = await ExtensionBridge(store: store).complete(claim: claim, resolution: .failure(.userRejected))
        XCTAssertEqual(completion, .persisted)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
    }

    @MainActor
    func testCanceledClaimCompletionReleasesOnlyAValidResolvedAttempt() async throws {
        for (index, valid) in [false, true].enumerated() {
            let fixture = try sameChainFixture(
                id: 76_003 + index, chainId: "0xa", address: "", host: "canceled-claim-\(index).example"
            )
            let entered = expectation(description: "Claim completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await completionBridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let pending = Task {
                await completionBridge.complete(claim: claim, resolution: .ethereumChain(valid ? "0xa" : "0x1"))
            }
            await fulfillment(of: [entered], timeout: 2)
            pending.cancel()
            gate.open()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
            XCTAssertEqual(try competingLock.tryAcquireExisting(), valid)
            competingLock.release()
            let abandoned = await completionBridge.abandon(claim: claim)
            XCTAssertEqual(abandoned, valid ? .ownershipLost : .persisted)
            let authority = try await removalSnapshot(host: fixture.request.host)
            XCTAssertEqual(authority.ethereumChainId, "0x1")
        }
    }

    @MainActor
    func testAuthorizationRequiresMatchingProfileAndNativeReceipt() async throws {
        let fixture = try makeTransactionFixture(id: 76_010)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let profile = UUID()
        let foreign = try profileFixture(fixture, profileIdentifier: profile)
        let foreignHandle = try accepted(await bridge.enqueue(ingress: foreign.ingress, profileIdentifier: profile)).handle
        let foreignClaim = try approvalClaim(await bridge.claim(handle: foreignHandle))
        XCTAssertTrue(foreignClaim.adoptForExecution())
        let foreignApproval = try reviewedApproval(foreignClaim, automaticNonce: "0x1")
        let ordinaryClaim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(ordinaryClaim.adoptForExecution())
        let wrongProfile = await bridge.authorize(claim: ordinaryClaim, approval: foreignApproval)
        XCTAssertEqual(wrongProfile, .ownershipLost)
        let ordinaryAbandoned = await bridge.abandon(claim: ordinaryClaim)
        XCTAssertEqual(ordinaryAbandoned, .persisted)
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date) else { return XCTFail("Expected native claim") }
        XCTAssertTrue(claim.adoptForExecution())
        let request = claim.request
        let account = try XCTUnwrap(request.authorizedAccount)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        guard case .approval(let intent) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: claim.binding, catalog: catalog),
              case .approveTransaction(let transaction) = intent.action,
              case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected transaction review") }
        let execution = try XCTUnwrap(preflightedTransactionForTesting(
            Self.preparedTransactionForStorage(transaction), reviewedNetwork: transaction.resolvedNetwork, approvedAccount: account
        ))
        let wrongReceipt = NativeDeliveryReceipt(nativeDeliveryNonce: snapshot.nativeDeliveryNonce, owner: storedRequestNativeOwner())
        let wrongApproval = try resolvedApprovalForTesting(snapshot: snapshot, action: intent.action, decision: .transaction(execution), approvedAt: clock.date, nativeReceipt: wrongReceipt)
        let rejected = await bridge.authorize(claim: claim, approval: wrongApproval)
        XCTAssertEqual(rejected, .ownershipLost)
        let validApproval = try reviewedApproval(claim)
        guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: validApproval),
              case .authorized(let foreignPermit) = await bridge.authorize(claim: foreignClaim, approval: foreignApproval) else {
            return XCTFail("The rightful receipt and profile must remain authorizable")
        }
        let abandoned = await bridge.abandon(permit: permit)
        let foreignAbandoned = await bridge.abandon(permit: foreignPermit)
        XCTAssertEqual(abandoned, .persisted)
        XCTAssertEqual(foreignAbandoned, .persisted)
    }

    @MainActor
    func testGrantKeepsConsentWhenAvailabilityRecoversBeforeStoreLock() async throws {
        try await verifyGrantAfterStoreLockContention(vaultInitiallyBusy: true)
    }

    @MainActor
    func testGrantKeepsConsentWhenOnlyTheStoreLockIsBusy() async throws {
        try await verifyGrantAfterStoreLockContention(vaultInitiallyBusy: false)
    }

    @MainActor
    func testGrantDoesNotRetryProcessingOrPublicationFailureAfterCoordinationWait() async throws {
        for failRead in [true, false] {
            let attempts = LockedTestValue(0)
            let failures = LockedTestValue(0)
            let failPersistence = LockedTestValue(false)
            let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
                dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                    fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                        let baseIO = io
                        io.readSnapshot = { url, maximumBytes in
                            if failRead, failPersistence.value,
                               url.deletingLastPathComponent().lastPathComponent == "profiles-v10" {
                                failures.increment()
                                return .unavailable
                            }
                            return baseIO.readSnapshot(url, maximumBytes)
                        }
                        io.replace = { data, url in
                            if !failRead, failPersistence.value,
                               url.deletingLastPathComponent().lastPathComponent == "profiles-v10" {
                                failures.increment()
                                throw Failure.injectedWrite
                            }
                            try baseIO.replace(data, url)
                        }
                    }, accountAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                        if attempts.increment() == 1 { throw .busy }
                        failPersistence.value = true
                        return WalletAccountAvailabilityLease(validate: { true })
                    }))
            let completionBridge = ExtensionBridge(store: store)
            bridge = completionBridge
            let fixture = try makeConnectionFixture(id: failRead ? 77_048 : 77_049, provider: .ethereum,
                host: failRead ? "failed-grant-read.example" : "failed-grant-publication.example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim, accounts: [authorityTestAccount()])
            let stopped = expectation(description: "Grant stops after persistence failure, read: \(failRead)")
            let finished = LockedTestValue(false)
            let pending = Task {
                let result = await completionBridge.complete(permit: execution.permit, result: execution.completion)
                finished.value = true
                stopped.fulfill()
                return result
            }
            defer { pending.cancel() }
            await fulfillment(of: [stopped], timeout: 2)
            if !finished.value { pending.cancel() }
            let result = await pending.value
            XCTAssertEqual(result, .retryablePersistenceFailure)
            XCTAssertEqual(attempts.value, 2)
            XCTAssertEqual(failures.value, 1)
            XCTAssertFalse(execution.permit.isExecuting)
        }
    }

    @MainActor
    func testUnrelatedCompletionDoesNotConsumeRightfulExecution() async throws {
        let firstFixture = try makeTransactionFixture(id: 76_050)
        let firstHandle = try accepted(await bridge.enqueue(ingress: firstFixture.ingress, profileIdentifier: nil)).handle
        let secondFixture = try makeTransactionFixture(id: 76_051)
        let secondHandle = try accepted(await bridge.enqueue(ingress: secondFixture.ingress, profileIdentifier: nil)).handle
        let first = try await reviewedExecution(approvalClaim(await bridge.claim(handle: firstHandle)))
        let second = try await reviewedExecution(approvalClaim(await bridge.claim(handle: secondHandle)), automaticNonce: "0x1")
        let mismatch = await completeReviewedExecution(first, result: second.completion, in: bridge)
        XCTAssertEqual(mismatch, .ownershipLost)
        XCTAssertTrue(first.permit.isExecuting)
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(firstHandle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        let firstResult = await completeReviewedExecution(first, in: bridge)
        let secondResult = await completeReviewedExecution(second, in: bridge)
        XCTAssertEqual(firstResult, .persisted)
        XCTAssertEqual(secondResult, .persisted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(firstHandle).path))
    }

    func testClosedUnapprovedCompletionObservesWithoutMaintenanceOrRepublication() async throws {
        for (index, writesBeforeFailing) in [false, true].enumerated() {
            let profileIdentifier = UUID()
            let fixture = try profileFixture(makeFixture(id: 76_060 + index * 3), profileIdentifier: profileIdentifier)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: profileIdentifier)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let expiring = try profileFixture(makeFixture(id: 76_061 + index * 3,
                admissionDeadline: clock.date.addingTimeInterval(1)), profileIdentifier: profileIdentifier)
            _ = try accepted(await bridge.enqueue(ingress: expiring.ingress, profileIdentifier: profileIdentifier))
            let abandoned = try profileFixture(makeFixture(id: 76_062 + index * 3), profileIdentifier: profileIdentifier)
            let abandonedHandle = try accepted(await bridge.enqueue(ingress: abandoned.ingress, profileIdentifier: profileIdentifier)).handle
            let abandonedClaim = try approvalClaim(await bridge.claim(handle: abandonedHandle))
            let publications = LockedTestValue(0)
            let synchronizations = LockedTestValue(0)
            let writer = makeBridge(clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                publications.withValue { $0 += 1 }
                if writesBeforeFailing { try baseIO.replace(data, url) }
                throw Failure.injectedWrite
            }
                    io.synchronizePublishedFile = { url in
                synchronizations.withValue { $0 += 1 }
                try baseIO.synchronizePublishedFile(url)
            }
                })
            let first = await writer.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(first, .retryablePersistenceFailure)
            abandonedClaim.releaseUnapproved()
            clock.setDate(clock.date.addingTimeInterval(2))
            let stored = try Data(contentsOf: profileURL(profileIdentifier))
            let repeated = await writer.complete(claim: claim, resolution: immediateResolution(for: fixture.request))
            XCTAssertEqual(repeated, writesBeforeFailing ? .persisted : .ownershipLost)
            XCTAssertEqual(publications.value, 1)
            XCTAssertEqual(synchronizations.value, writesBeforeFailing ? 1 : 0)
            XCTAssertEqual(try Data(contentsOf: profileURL(profileIdentifier)), stored)
        }
    }

    @MainActor
    func testSigningAuthorityGateHoldsTheCommonStoreLockAndPropagatesOperationFailure() async throws {
        let fixture = try makeTransactionFixture(id: 76_110, host: "signing-gate.example")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let execution = try await reviewedExecution(claim)
        defer { execution.releaseLease() }
        let contender = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        let result = try execution.permit.withCurrentAuthority {
            XCTAssertFalse(try contender.tryAcquireExisting())
            return 42
        }
        XCTAssertEqual(result, 42)
        XCTAssertThrowsError(try execution.permit.withCurrentAuthority { () throws -> Int in
            throw Failure.injectedWrite
        })
        XCTAssertTrue(try contender.tryAcquireExisting())
        contender.release()
    }

    @MainActor
    func testSigningAuthorityGateRejectsRevocationExpirationAndReleasedExecution() async throws {
        for (index, invalidation) in ["revoked", "expired", "released", "removedWallet"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_120 + index, host: "signing-gate-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let execution = try await reviewedExecution(claim)
            defer { execution.releaseLease() }
            XCTAssertEqual(execution.permit.withCurrentAuthority { true }, true)
            switch invalidation {
            case "revoked":
                guard case .snapshot(let current) = await bridge.configurationSnapshot(
                    configurationKey: fixture.request.configurationKey, profileIdentifier: nil
                ), case .revoked = await bridge.revoke(
                    configurationKey: fixture.request.configurationKey, provider: .ethereum,
                    attempt: attempt(for: 77_120 + index), expected: current.version, profileIdentifier: nil
                ) else { return XCTFail("Expected provider revocation") }
            case "expired":
                clock.setDate(execution.executionDeadline)
            case "removedWallet":
                let account = try XCTUnwrap(execution.request.authorizedAccount)
                try removalStore().withRevokedWalletAuthority(matching: .wallet(id: account.walletID)) {}
            default:
                execution.releaseLease()
            }
            var entered = false
            let result = execution.permit.withCurrentAuthority {
                entered = true
                return 42
            }
            XCTAssertNil(result, invalidation)
            XCTAssertFalse(entered, invalidation)
        }
    }

    @MainActor
    func testAuthorizationRejectsAbandonedExpiredAndRevokedClaims() async throws {
        for (index, invalidation) in ["abandoned", "expired", "revoked"].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_020 + index, host: "boundary-\(index).example")
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try reviewedApproval(claim)
            switch invalidation {
            case "abandoned":
                let abandoned = await bridge.abandon(claim: claim)
                XCTAssertEqual(abandoned, .persisted)
            case "expired":
                clock.setDate(claim.executionDeadline)
            default:
                guard case .snapshot(let authority) = await bridge.configurationSnapshot(configurationKey: fixture.request.configurationKey, profileIdentifier: nil),
                      case .revoked = await bridge.revoke(configurationKey: fixture.request.configurationKey, provider: .ethereum, attempt: attempt(for: 77_020 + index), expected: authority.version, profileIdentifier: nil) else { return XCTFail("Expected revocation") }
            }
            let result = await bridge.authorize(claim: claim, approval: approval)
            XCTAssertEqual(result, .ownershipLost)
            claim.releaseUnapproved()
        }
    }

    @MainActor
    func testTransferredClaimAliasesCannotReleaseOrCompleteTheirPermit() async throws {
        let fixture = try makeTransactionFixture(id: 990)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let copy = claim
        let execution = try await reviewedExecution(claim)
        let abandoned = await bridge.abandon(claim: copy)
        let completion = await bridge.complete(claim: copy, resolution: .failure(.userRejected))
        XCTAssertEqual(abandoned, .ownershipLost)
        XCTAssertEqual(completion, .ownershipLost)
        XCTAssertFalse(copy.adoptForExecution())
        copy.releaseUnapproved()
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        competingLock.release()
        let completed = await completeReviewedExecution(execution)
        XCTAssertEqual(completed, .persisted)
        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(NSDictionary(dictionary: delivered), NSDictionary(dictionary: execution.response.json(messages: .testingEnglish)))
    }

    @MainActor
    func testConcurrentAuthorizationOfCopiedClaimHasOneOwner() async throws {
        let fixture = try makeTransactionFixture(id: 76_030)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(claim.adoptForExecution())
        let firstApproval = try reviewedApproval(claim)
        let secondApproval = try reviewedApproval(claim)
        let firstStore = makeBridge(clock: { [clock = clock!] in clock.date })
        let secondStore = makeBridge(clock: { [clock = clock!] in clock.date })
        let copiedClaim = claim
        async let firstResult = firstStore.authorize(claim: claim, approval: firstApproval)
        async let secondResult = secondStore.authorize(claim: copiedClaim, approval: secondApproval)
        let results = await [firstResult, secondResult]
        let permits = results.compactMap { result -> ExtensionBridge.ApprovedExecutionPermit? in
            guard case .authorized(let permit) = result else { return nil }
            return permit
        }
        XCTAssertEqual(permits.count, 1)
        XCTAssertEqual(results.filter { $0 == .ownershipLost }.count, 1)
        let permit = try XCTUnwrap(permits.first)
        copiedClaim.releaseUnapproved()
        let staleAbandon = await secondStore.abandon(claim: copiedClaim)
        XCTAssertEqual(staleAbandon, .ownershipLost)
        let competingLock = AuthorityFileLock(fileURL: operationLockURL(handle))
        XCTAssertFalse(try competingLock.tryAcquireExisting())
        competingLock.release()
        XCTAssertTrue(permit.consumeExecution())
        XCTAssertFalse(permit.consumeExecution())
        let completion = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
        let completed = await firstStore.complete(permit: permit, result: completion)
        XCTAssertEqual(completed, .persisted)
    }

    @MainActor
    func testAuthorizationCompetesAtomicallyWithUnapprovedTermination() async throws {
        for (index, completes) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_040 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try reviewedApproval(claim)
            let authorizer = makeBridge(clock: { [clock = clock!] in clock.date })
            let terminator = makeBridge(clock: { [clock = clock!] in clock.date })
            let copiedClaim = claim
            async let authorization = authorizer.authorize(claim: claim, approval: approval)
            async let termination = completes
                ? terminator.complete(claim: copiedClaim, resolution: .failure(.userRejected))
                : terminator.abandon(claim: copiedClaim)
            let (authorized, terminated) = await (authorization, termination)
            switch authorized {
            case .authorized(let permit):
                XCTAssertEqual(terminated, .ownershipLost)
                claim.releaseUnapproved()
                let lock = AuthorityFileLock(fileURL: operationLockURL(handle))
                XCTAssertFalse(try lock.tryAcquireExisting())
                lock.release()
                XCTAssertTrue(permit.consumeExecution())
                let result = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
                let completed = await authorizer.complete(permit: permit, result: result)
                XCTAssertEqual(completed, .persisted)
            case .ownershipLost:
                XCTAssertEqual(terminated, .persisted)
                XCTAssertFalse(claim.adoptForExecution())
                guard case .found(let snapshot) = await bridge.load(handle: handle) else {
                    return XCTFail("Expected the winning terminal state")
                }
                XCTAssertEqual(snapshot.phase, completes ? .responded : .queued)
            case .nonceConflict, .preflightExpired, .retryablePersistenceFailure:
                XCTFail("An uncontended store must produce one lifecycle winner")
            }
        }
    }

    @MainActor
    private func verifyGrantAfterStoreLockContention(vaultInitiallyBusy: Bool) async throws {
        let attempts = LockedTestValue(0)
        let validations = LockedTestValue(0)
        let retried = expectation(description: "Available grant retries while the store lock is held")
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL,
            dependencies: storeDependenciesForTesting(clock: { [clock = clock!] in clock.date },
                accountAvailability: { _ throws(WalletAccountAvailability.AcquisitionError) in
                    let attempt = attempts.increment()
                    if vaultInitiallyBusy && attempt == 1 { throw .busy }
                    if attempt == 3 { retried.fulfill() }
                    return WalletAccountAvailabilityLease(validate: { validations.increment(); return true })
                }))
        let completionBridge = ExtensionBridge(store: store)
        bridge = completionBridge
        let fixture = try makeConnectionFixture(id: 77_047, provider: .ethereum, host: "contended-grant.example")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let claim = try approvalClaim(await bridge.claim(handle: handle))
        let account = authorityTestAccount()
        let execution = try await reviewedExecution(claim, accounts: [account])
        let holder = AuthorityFileLock(fileURL: rootURL.appendingPathComponent("bridge-v9.lock"))
        XCTAssertTrue(try holder.tryAcquireExisting())
        let finished = LockedTestValue(false)
        let pending = Task {
            let result = await completionBridge.complete(permit: execution.permit, result: execution.completion)
            finished.value = true
            return result
        }
        defer { holder.release(); pending.cancel() }
        await fulfillment(of: [retried], timeout: 2)
        XCTAssertTrue(execution.permit.isExecuting)
        XCTAssertFalse(finished.value)
        XCTAssertEqual(validations.value, 0)
        holder.release()
        let result = await pending.value
        XCTAssertEqual(result, .persisted)
        XCTAssertEqual(validations.value, 1)
        XCTAssertFalse(execution.permit.isExecuting)
        guard case .snapshot(let granted) = await completionBridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected committed account grant") }
        let repeated = await completionBridge.complete(permit: execution.permit, result: execution.completion)
        XCTAssertEqual(repeated, .persisted)
        XCTAssertEqual(validations.value, 1)
        guard case .snapshot(let unchanged) = await completionBridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expected unchanged repeated completion") }
        XCTAssertEqual(unchanged.version, granted.version)
        let delivery = try await deliveredAuthority(handle)
        XCTAssertNil(delivery.response["error"])
        XCTAssertEqual(delivery.response["result"] as? [String], [account.normalizedAddress])
        XCTAssertEqual(delivery.response["approvalCommitted"] as? Bool, true)
    }
}

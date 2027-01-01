import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNativeClaimTests: StoredRequestTestCase {
    func testNativeClaimExecutesWithoutWorkerAndExpiresOnNativeDeadline() async throws {
        let fixture = try makeFixture(id: 60_030, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let claim = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date)
        guard case .claimed(let nativeClaim) = claim else { return XCTFail("Native approval must execute directly") }
        XCTAssertEqual(nativeClaim.executionDeadline, clock.date.addingTimeInterval(150))
        let competing = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: clock.date)
        XCTAssertEqual(competing, .executing)
        XCTAssertTrue(nativeClaim.adoptForExecution())
        clock.setDate(nativeClaim.executionDeadline)
        let expiredCompletion = await bridge.complete(claim: nativeClaim, resolution: immediateResolution(for: fixture.request))
        XCTAssertEqual(expiredCompletion, .ownershipLost)
        nativeClaim.releaseUnapproved()
    }

    func testNativeClaimCannotReviveApprovalAfterAuthorityRevocation() async throws {
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_032)
        let signing = try await admittedSigning(account, id: 60_033)
        _ = try await recordNativeDelivery(handle: signing.handle)
        let approvedAt = clock.date
        guard case .found(let delivered) = await bridge.load(handle: signing.handle),
              let receipt = delivered.nativeDeliveryReceipt,
              case .snapshot(let current) = await bridge.configurationSnapshot(
                configurationKey: signing.request.configurationKey, profileIdentifier: nil
              ), case .revoked = await bridge.revoke(
                configurationKey: signing.request.configurationKey, provider: .ethereum,
                attempt: attempt(for: 60_034), expected: current.version, profileIdentifier: nil
              ) else { return XCTFail("Expected revocation after delivery") }
        let consent = try await Self.reviewedConsent(delivered, approvedAt: approvedAt, nativeReceipt: receipt)
        let result = await bridge.claimNativeExecution(consent: consent)
        XCTAssertEqual(result, .responded)
        let response = try await deliveredAuthority(signing.handle)
        XCTAssertEqual((response.response["error"] as? [String: Any])?["code"] as? Int, 4100)
    }

    @MainActor
    func testPreviousPermitCannotCommitANewerNativeClaim() async throws {
        let fixture = try makeTransactionFixture(id: 60_035)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let originalClaim = try approvalClaim(await bridge.claim(handle: handle))
        let originalPermit = try await reviewedExecution(originalClaim)
        let rollback = await bridge.abandon(permit: originalPermit.permit)
        XCTAssertEqual(rollback, .persisted)

        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        guard case .claimed(let currentClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim") }
        let currentPermit = try await reviewedExecution(currentClaim)
        defer { currentPermit.releaseLease() }
        let staleCheckpoint = await prepareReviewedBroadcast(originalPermit, in: bridge)
        let staleCompletion = await completeReviewedExecution(originalPermit, in: bridge)
        XCTAssertEqual(staleCheckpoint, .ownershipLost)
        XCTAssertEqual(staleCompletion, .ownershipLost)
        guard case .found(let current) = await bridge.load(handle: handle) else {
            return XCTFail("Expected current claim to survive stale commits")
        }
        XCTAssertEqual(current.nativeExecutionContext, try nativeApproval(currentClaim).context)
        XCTAssertTrue(current.hasActiveExecution)
        let checkpoint = await prepareReviewedBroadcast(currentPermit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let completion = await completeReviewedExecution(currentPermit, in: bridge)
        XCTAssertEqual(completion, .persisted)
    }

    func testConcurrentNativeClaimersPersistOnlyOneAtomicTransition() async throws {
        let fixture = try makeFixture(id: 60_031, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let owner = storedRequestNativeOwner()
        let delivered = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
        )
        XCTAssertEqual(delivered, .persisted)
        let now = clock.date
        let writes = LockedTestValue(0)
        let baseIO = ExtensionRequestStoreFiles.IO.live(directoryBoundary: rootURL)
        let atomicWrite: @Sendable (Data, URL) throws -> Void = { data, url in
            writes.withValue { $0 += 1 }
            let profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
            ) as? [String: Any])
            let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
            let state = try XCTUnwrap(records.first?["state"] as? [String: Any])
            XCTAssertEqual(Set(state.keys), ["claimed"])
            try baseIO.replace(data, url)
        }
        let first = makeBridge(clock: { now },
            configureIO: { io in
                io.replace = atomicWrite
            })
        let second = makeBridge(clock: { now },
            configureIO: { io in
                io.replace = atomicWrite
            })
        let consent = try await nativeConsent(handle: admission.handle, approvedAt: now)
        async let firstResult = first.claimNativeExecution(consent: consent)
        async let secondResult = second.claimNativeExecution(consent: consent)
        let results = await [firstResult, secondResult]
        let claims = results.compactMap { result -> ExtensionBridge.ApprovalClaim? in
            guard case .claimed(let claim) = result else { return nil }
            return claim
        }
        defer { claims.forEach { $0.releaseUnapproved() } }
        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(results.filter { $0 == .executing }.count, 1)
        XCTAssertEqual(writes.value, 1)
        guard case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected persisted execution")
        }
        XCTAssertTrue(snapshot.hasActiveExecution)
        XCTAssertFalse(snapshot.isQueuedForNativeApproval)
        XCTAssertEqual(snapshot.nativeApproval?.approvedAt, now)
        XCTAssertEqual(snapshot.nativeExecutionContext, try claims.first.map { try nativeApproval($0).context })
    }

    @MainActor
    func testReturnToReviewRequiresFreshConsentAndPreservesRequestIdentity() async throws {
        for native in [false, true] {
            let fixture = try makeTransactionFixture(id: native ? 60_052 : 60_051)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let original) = await bridge.load(handle: handle) else {
                return XCTFail("Expected original review")
            }
            let consent = try Self.reviewedConsent(original, approvedAt: clock.date)
            let claim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: consent) else {
                    return XCTFail("Expected native claim")
                }
                claim = value
            } else {
                claim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(claim.adoptForExecution())
            let oldApproval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision
            )).get()
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .persisted)
            XCTAssertFalse(consent.authorizationIsAvailable)
            XCTAssertFalse(claim.adoptForExecution())
            XCTAssertFalse(FileManager.default.fileExists(atPath: operationLockURL(handle).path))
            guard case .found(let pending) = await bridge.load(handle: handle),
                  case .queued = pending.state else { return XCTFail("Expected a fresh pending review") }
            XCTAssertEqual(pending.requestBinding, original.requestBinding)
            XCTAssertEqual(pending.nativeDeliveryReceipt, original.nativeDeliveryReceipt)
            XCTAssertEqual(pending.nativeDeliveryNonce, original.nativeDeliveryNonce)
            XCTAssertEqual(pending.createdAt, original.createdAt)
            XCTAssertEqual(pending.request?.admissionDeadline, original.request?.admissionDeadline)
            XCTAssertNil(pending.nativeApproval)
            XCTAssertNil(pending.nativeExecutionContext)
            let stored = try Data(contentsOf: defaultProfileURL)
            if native {
                let writer = try XCTUnwrap(bridge)
                async let first = writer.claimNativeExecution(consent: consent)
                async let second = writer.claimNativeExecution(consent: consent)
                let repeated = await [first, second]
                XCTAssertEqual(repeated, [.reviewRequired, .reviewRequired])
                XCTAssertEqual(try Data(contentsOf: defaultProfileURL), stored)
            }
            let freshConsent = try Self.reviewedConsent(pending, approvedAt: consent.approvedAt)
            XCTAssertFalse(freshConsent.sharesAuthorization(with: consent))
            let freshClaim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let value) = await bridge.claimNativeExecution(consent: freshConsent) else {
                    return XCTFail("Expected a fresh native claim")
                }
                freshClaim = value
            } else {
                freshClaim = try approvalClaim(await bridge.claim(handle: handle))
            }
            XCTAssertTrue(freshClaim.adoptForExecution())
            let staleAuthorization = await bridge.authorize(claim: freshClaim, approval: oldApproval)
            XCTAssertEqual(staleAuthorization, .ownershipLost)
            XCTAssertTrue(freshConsent.authorizationIsAvailable)
            let freshApproval = try freshConsent.resolve(context: approvalResolutionContextForTesting(
                action: freshConsent.intent.action, decision: freshConsent.decision
            )).get()
            guard case .authorized(let permit) = await bridge.authorize(claim: freshClaim, approval: freshApproval) else {
                return XCTFail("The fresh consent must still authorize")
            }
            let abandoned = await bridge.abandon(permit: permit)
            XCTAssertEqual(abandoned, .persisted)
            if !native { _ = await bridge.reject(handle: handle) }
        }
    }

    @MainActor
    func testNativeReviewRetryFencesConcurrentOldClaimsAndReplacementConsent() async throws {
        let fixture = try makeTransactionFixture(id: 60_053)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            return XCTFail("Expected native request")
        }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        let replacement = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
        guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
            return XCTFail("Expected native claim")
        }
        XCTAssertTrue(claim.adoptForExecution())
        let originalData = try Data(contentsOf: defaultProfileURL)
        let mismatchedReturn = await bridge.returnToReview(claim: claim, consent: replacement)
        XCTAssertEqual(mismatchedReturn, .ownershipLost)
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), originalData)
        XCTAssertTrue(consent.authorizationIsAvailable)
        let replacementApproval = try replacement.resolve(context: approvalResolutionContextForTesting(
            action: replacement.intent.action, decision: replacement.decision
        )).get()
        let mismatchedAuthorization = await bridge.authorize(claim: claim, approval: replacementApproval)
        XCTAssertEqual(mismatchedAuthorization, .ownershipLost)
        XCTAssertTrue(replacement.authorizationIsAvailable)
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let writer = try XCTUnwrap(bridge)
        async let returning = writer.returnToReview(claim: claim, consent: consent)
        async let first = observer.claimNativeExecution(consent: consent)
        async let second = observer.claimNativeExecution(consent: consent)
        let returned = await returning
        let attempts = await [first, second]
        XCTAssertEqual(returned, .persisted)
        XCTAssertTrue(attempts.allSatisfy { $0 == .executing || $0 == .reviewRequired })
        let replay = await observer.claimNativeExecution(consent: consent)
        XCTAssertEqual(replay, .reviewRequired)
        guard case .found(let pending) = await bridge.load(handle: handle),
              case .queued(_, .delivered) = pending.state else {
            return XCTFail("Old attempts must leave the new review pending")
        }
        XCTAssertEqual(pending.nativeDeliveryReceipt, snapshot.nativeDeliveryReceipt)
    }

    @MainActor
    func testReturnToReviewCannotUndoAuthorizationExecutionBroadcastOrCompletion() async throws {
        for (index, stage) in ["unadopted", "authorized", "executing", "broadcast", "completed"].enumerated() {
            let fixture = try makeTransactionFixture(id: 60_060 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected claim")
            }
            var retainedPermit: ExtensionBridge.ApprovedExecutionPermit?
            if stage != "unadopted" {
                XCTAssertTrue(claim.adoptForExecution())
                let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                    action: consent.intent.action, decision: consent.decision
                )).get()
                let authorization = await bridge.authorize(claim: claim, approval: approval)
                guard case .authorized(let permit) = authorization else {
                    return XCTFail("Expected permit for \(stage), received \(authorization)")
                }
                retainedPermit = permit
                if stage != "authorized" { XCTAssertTrue(permit.consumeExecution()) }
                if stage == "broadcast" {
                    let broadcast = try await preparedBroadcastForTesting(permit: permit, clock: { [clock = clock!] in clock.date })
                    guard case .prepared = await bridge.prepareBroadcast(permit: permit, broadcast: broadcast) else {
                        return XCTFail("Expected broadcast checkpoint")
                    }
                } else if stage == "completed" {
                    let completion = try XCTUnwrap(ApprovedCompletion.failure(.userRejected, permit: permit))
                    let completed = await bridge.complete(permit: permit, result: completion)
                    XCTAssertEqual(completed, .persisted)
                }
            }
            let before = try Data(contentsOf: defaultProfileURL)
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .ownershipLost, stage)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before, stage)
            retainedPermit?.releaseLease()
            claim.releaseUnapproved()
            await bridge.performMaintenance(profileIdentifier: nil)
            if stage == "authorized" {
                let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
                let entries = try nonceReservations(in: Data(contentsOf: journal))
                if entries.contains(where: { $0["requestID"] as? Int == handle.id &&
                    ["reserved", "broadcasting"].contains($0["phase"] as? String ?? "") }) {
                    let alias = rootURL.appendingPathComponent("ethereum-owner-" + operationLockURL(handle).lastPathComponent)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path),
                                  "Maintenance removed the alternate lock name for an active nonce owner")
                }
            }
        }
    }

    @MainActor
    func testReturnToReviewCannotExtendDeadlineOrUndoRevocation() async throws {
        for revoked in [false, true] {
            let fixture = try makeTransactionFixture(id: revoked ? 60_071 : 60_070)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected claim")
            }
            XCTAssertTrue(claim.adoptForExecution())
            if revoked {
                try removalStore().withRevokedWalletAuthority(matching: .wallet(id: authorityTestAccount().walletID)) {}
            } else {
                clock.setDate(claim.executionDeadline)
            }
            let returned = await bridge.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, .ownershipLost)
            claim.releaseUnapproved()
            guard case .found(let terminal) = await bridge.load(handle: handle) else { return XCTFail("Expected retained response") }
            XCTAssertEqual(terminal.phase, .responded)
            XCTAssertNil(terminal.nativeDeliveryReceipt)
        }
    }

    @MainActor
    func testReturnToReviewConfirmsDurablePublicationBeforeReleasingLease() async throws {
        for (index, mode) in ["beforeWrite", "afterWrite", "failedSync"].enumerated() {
            let fixture = try makeTransactionFixture(id: 60_080 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            _ = try await recordNativeDelivery(handle: handle)
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { return XCTFail("Expected request") }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date)
            guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected native claim")
            }
            XCTAssertTrue(claim.adoptForExecution())
            let lockURL = operationLockURL(handle)
            let synchronizations = LockedTestValue(0)
            let writer = makeBridge(
                clock: { [clock = clock!] in clock.date },
                configureIO: { io in
                    let baseIO = io
                    io.replace = { data, url in
                    XCTAssertFalse(consent.authorizationIsAvailable)
                    let contender = AuthorityFileLock(fileURL: lockURL)
                    XCTAssertFalse(try contender.tryAcquireExisting())
                    if mode != "beforeWrite" { try baseIO.replace(data, url) }
                    throw Failure.injectedWrite
                }
                    io.synchronizePublishedFile = { url in
                    synchronizations.withValue { $0 += 1 }
                    let contender = AuthorityFileLock(fileURL: lockURL)
                    XCTAssertFalse(try contender.tryAcquireExisting())
                    if mode == "failedSync" { throw Failure.injectedWrite }
                    try baseIO.synchronizePublishedFile(url)
                }
                }
            )
            let returned = await writer.returnToReview(claim: claim, consent: consent)
            XCTAssertEqual(returned, mode == "afterWrite" ? .persisted : .retryablePersistenceFailure, mode)
            XCTAssertEqual(synchronizations.value, mode == "beforeWrite" ? 0 : 1, mode)
            XCTAssertFalse(consent.authorizationIsAvailable)
            if mode == "afterWrite" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
                guard case .found(let pending) = await bridge.load(handle: handle),
                      case .queued(_, .delivered) = pending.state else {
                    return XCTFail("Durable read-back must preserve a fresh review")
                }
            } else {
                let contender = AuthorityFileLock(fileURL: lockURL)
                XCTAssertFalse(try contender.tryAcquireExisting())
                claim.releaseUnapproved()
                let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
                _ = await bridge.interruptNativeApproval(
                    handle: handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
                )
            }
        }
    }

    func testNativeClaimExpiresWhenProfileReadCrossesAdmissionDeadline() async throws {
        let callbackClock = clock!
        let account = authorityTestAccount()
        _ = try await grantAuthority(account, id: 60_080)
        let fixture = try makeTransactionFixture(id: 60_081, admissionDeadline: clock.date.addingTimeInterval(1))
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let owner = storedRequestNativeOwner()
        let receipt = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
        )
        XCTAssertEqual(receipt, .persisted)
        clock.setDate(fixture.request.admissionDeadline.addingTimeInterval(-0.01))
        let approvedAt = clock.date
        let consent = try await nativeConsent(handle: admission.handle, approvedAt: approvedAt)
        let writes = LockedTestValue(0)
        let claimingWriter = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                writes.withValue { $0 += 1 }
                let profile = try XCTUnwrap(PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil
                ) as? [String: Any])
                let records = try XCTUnwrap(profile["records"] as? [[String: Any]])
                let record = try XCTUnwrap(records.first { $0["id"] as? Int == fixture.request.id })
                let state = try XCTUnwrap(record["state"] as? [String: Any])
                XCTAssertNotNil(state["completed"], "Expiry must be written instead of an invalid execution context")
                try baseIO.replace(data, url)
            }
                io.readSnapshot = { url, maximumBytes in
                let result = baseIO.readSnapshot(url, maximumBytes)
                callbackClock.setDate(fixture.request.admissionDeadline.addingTimeInterval(0.01))
                return result
            }
            }
        )
        let result = await claimingWriter.claimNativeExecution(consent: consent)
        XCTAssertEqual(result, .responded)
        XCTAssertEqual(writes.value, 1)
        let delivery = try await deliveredAuthority(admission.handle)
        XCTAssertEqual((delivery.response["error"] as? [String: Any])?["code"] as? Int,
                       ProviderResponseError.userRejectedCode)
        guard case .snapshot(let readable) = await bridge.configurationSnapshot(
            configurationKey: fixture.request.configurationKey, profileIdentifier: nil
        ) else { return XCTFail("Expired claiming must preserve the readable profile") }
        XCTAssertEqual(readable.ethereumAccount, account)
    }

    func testNativeClaimPreservesApprovalTimeAcrossFailedWritesAndRejectsDuplicateExecution()
        async throws {
        let failWrites = LockedTestValue(false)
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                let baseIO = io
                io.replace = { data, url in
                if failWrites.value, url.pathExtension == "state" {
                    throw Failure.injectedWrite
                }
                try baseIO.replace(data, url)
            }
            }
        )
        let fixture = try makeFixture(id: 719, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress, profileIdentifier: nil
        ))
        let delivered = try await recordNativeDelivery(handle: admission.handle)
        XCTAssertEqual(delivered, .persisted)
        let approvedAt = clock.date
        failWrites.value = true
        let failed = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        )
        XCTAssertEqual(failed, .unavailable)
        clock.setDate(clock.date.addingTimeInterval(60))
        failWrites.value = false
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected the delayed native decision") }
        XCTAssertEqual(try nativeApproval(claim).approvedAt, approvedAt)
        XCTAssertEqual(try nativeApproval(claim).context.observedAt, clock.date)
        clock.setDate(clock.date.addingTimeInterval(10))
        for time in [approvedAt, clock.date] {
            let duplicate = await claimDeliveredNativeExecution(
                in: bridge, handle: admission.handle, approvedAt: time
            )
            XCTAssertEqual(duplicate, .executing)
        }
        let released = await bridge.abandon(claim: claim)
        XCTAssertEqual(released, .persisted)
    }

    func testNativeClaimIsProfileScopedAndReleaseIsTerminal() async throws {
        let profile = UUID()
        let fixture = try makeFixture(id: 720, name: "requestAccounts")
        let handle = try accepted(await bridge.enqueue(
            ingress: try profileFixture(fixture, profileIdentifier: profile).ingress,
            profileIdentifier: profile
        )).handle
        let delivered = try await recordNativeDelivery(handle: handle)
        XCTAssertEqual(delivered, .persisted)
        let approvedAt = clock.date
        clock.setDate(clock.date.addingTimeInterval(10))
        guard case .found(let snapshot) = await bridge.load(handle: handle) else {
            return XCTFail("Expected delivered snapshot")
        }
        XCTAssertNil(snapshot.nativeApproval)
        XCTAssertNil(snapshot.nativeExecutionContext)
        XCTAssertFalse(snapshot.hasActiveExecution)
        guard case .executing = await bridge.claim(handle: handle) else {
            return XCTFail("Popup claim must not consume native delivery")
        }
        let wrongProfileHandle = RequestHandle(
            id: handle.id, token: handle.token, profileIdentifier: nil
        )
        guard case .missing = await claimDeliveredNativeExecution(
            in: bridge, handle: wrongProfileHandle, approvedAt: approvedAt
        ) else { return XCTFail("Expected profile isolation") }
        guard case .claimed(let nativeClaim) = await claimDeliveredNativeExecution(
            in: bridge, handle: handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected native claim") }
        XCTAssertEqual(try nativeApproval(nativeClaim).approvedAt, approvedAt)
        let releasedClaim = await bridge.abandon(claim: nativeClaim)
        XCTAssertEqual(releasedClaim, .persisted)
        guard case .found(let released) = await bridge.load(handle: handle) else {
            return XCTFail("Expected released snapshot")
        }
        XCTAssertEqual(released.phase, .responded)
        XCTAssertNil(released.nativeApproval)
        let reclaimed = await claimDeliveredNativeExecution(in: bridge, handle: handle, approvedAt: approvedAt)
        XCTAssertEqual(reclaimed, .responded)
    }

    @MainActor
    func testCanceledNativeStoreHopCannotCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 733)

        _ = execution.permit.recoveryResponse
        let checkpointTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await prepareReviewedBroadcast(execution.permit)
        }
        let checkpoint = await checkpointTask.value
        XCTAssertEqual(checkpoint, .ownershipLost)
        let rollback = await bridge.abandon(permit: execution.permit.permit)
        XCTAssertEqual(rollback, .persisted)
        let received = try responseJSON(await bridge.prepareResponseDelivery(
            handle: execution.handle, configurationKey: execution.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((received["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    func testNativeExecutionRequiresExactReceiptAndValidApprovalTime() async throws {
        let fixture = try makeFixture(id: 734, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        _ = try await recordNativeDelivery(handle: admission.handle)
        guard case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected delivered request")
        }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let approvedAt = clock.date
        let original = try Data(contentsOf: defaultProfileURL)
        for mismatch in ["nonce", "runtime", "future", "past"] {
            let timestamp: Date
            switch mismatch {
            case "future": timestamp = approvedAt.addingTimeInterval(1)
            case "past": timestamp = snapshot.createdAt.addingTimeInterval(-1)
            default: timestamp = approvedAt
            }
            let consent = try await Self.reviewedConsent(
                snapshot, approvedAt: timestamp,
                nativeReceipt: .init(
                    nativeDeliveryNonce: mismatch == "nonce" ? .init(value: UUID()) : receipt.nativeDeliveryNonce,
                    owner: storedRequestNativeOwner(runtime: mismatch == "runtime" ? UUID() : receipt.owner.runtimeInstanceIdentifier)
                )
            )
            let claim = await bridge.claimNativeExecution(consent: consent)
            XCTAssertEqual(claim, .ownershipLost, mismatch)
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original, mismatch)
        }
        guard case .claimed(let claimed) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: approvedAt
        ) else { return XCTFail("Expected exact receipt to claim execution") }
        let fields = try firstStoredNativeApproval("claimed")
        XCTAssertEqual(Set(fields.keys), ["approvedAt", "receipt"])
        let abandoned = await bridge.abandon(claim: claimed)
        XCTAssertEqual(abandoned, .persisted)
        let lateConsent = try await Self.reviewedConsent(snapshot, approvedAt: approvedAt)
        let lateClaim = await bridge.claimNativeExecution(consent: lateConsent)
        XCTAssertEqual(lateClaim, .responded)
        let fresh = try accepted(await bridge.enqueue(ingress: makeFixture(id: 735).ingress, profileIdentifier: nil))
        XCTAssertNotEqual(fresh.handle.token, admission.handle.token)
        guard case .found(let freshSnapshot) = await bridge.load(handle: fresh.handle),
              case .queued(_, .unowned) = freshSnapshot.state else {
            return XCTFail("A new request must start without authorization")
        }
    }

    @MainActor
    func testOrphanedNativeExecutionIsInterruptedWithoutReplay() async throws {
        let execution = try await makeExecutableNativePermit(id: 721)

        execution.permit.releaseLease()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let result = try responseJSON(await observer.prepareResponseDelivery(
            handle: execution.handle, configurationKey: execution.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((result["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
        let claimed = await claimDeliveredNativeExecution(in: observer, handle: execution.handle, approvedAt: clock.date)
        XCTAssertEqual(claimed, .responded)
        let lateCompletion = await completeReviewedExecution(execution.permit)
        XCTAssertEqual(lateCompletion, .persisted)
        let unchanged = try responseJSON(await observer.prepareResponseDelivery(
            handle: execution.handle, configurationKey: execution.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((unchanged["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    @MainActor
    func testNativeInterruptionVerifiesReservedNonceBeforeCompletingLiveCheckpoint() async throws {
        let execution = try await makeExecutableNativePermit(id: 77_465)
        defer { execution.permit.releaseLease() }
        guard case .found(let snapshot) = await bridge.load(handle: execution.handle) else {
            return XCTFail("Expected native execution")
        }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let profileURL = defaultProfileURL
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, url in
                try replace(data, url)
                if url == profileURL { throw Failure.injectedWrite }
            }
        })
        let prepared = await prepareReviewedBroadcast(execution.permit, in: writer)
        XCTAssertEqual(prepared, .retryablePersistenceFailure)
        XCTAssertNil(execution.permit.dispatch)

        let indexURL = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        let observer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let read = io.readSnapshot
            io.readSnapshot = { url, limit in url == indexURL ? .unavailable : read(url, limit) }
        })
        func interrupt(_ store: ExtensionBridge, runtime: UUID) async -> ExtensionBridge.NativeInterruptionResult {
            await store.interruptNativeApproval(handle: execution.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                                                runtimeInstanceIdentifier: runtime)
        }
        let wrongOwner = await interrupt(observer, runtime: UUID())
        XCTAssertEqual(wrongOwner, .ownershipLost)
        let deferred = await interrupt(observer, runtime: receipt.owner.runtimeInstanceIdentifier)
        XCTAssertEqual(deferred, .retryablePersistenceFailure)
        _ = try firstStoredState("broadcastPrepared")
        let interrupted = await interrupt(bridge, runtime: receipt.owner.runtimeInstanceIdentifier)
        XCTAssertEqual(interrupted, .responseReady)
        let delivered = try await deliveredAuthority(execution.handle)
        XCTAssertEqual(delivered.response as NSDictionary, notSubmittedResponse(for: execution.request).json(messages: .testingEnglish) as NSDictionary)
        let retried = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(retried, .ownershipLost)
        XCTAssertNil(execution.permit.dispatch)
    }

    @MainActor
    func testLateNativeBroadcastOutcomeSurvivesAnAlreadyDeliveredInterruption() async throws {
        let journal = rootURL.appendingPathComponent("ethereum-nonce-reservations.state")
        for (index, scenario) in [(false, false), (true, false), (false, true), (true, true)].enumerated() {
            let (rejected, journalUnavailable) = scenario
            let execution = try await makeExecutableNativePermit(id: 77_780 + index)
            guard case .found(let snapshot) = await bridge.load(handle: execution.handle) else { throw Failure.expectedValue }
            let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
            let owner = execution.permit
            let checkpointed = await prepareReviewedBroadcast(owner)
            XCTAssertEqual(checkpointed, .persisted)
            let checkpoint = try Data(contentsOf: defaultProfileURL)
            let sender = StorageBroadcastSender()
            if rejected { sender.ethereumOutcome = .rejected(.ethereum(.rpc(.serverError(-32_000, "insufficient funds")))) }
            let broadcast = try XCTUnwrap(owner.broadcast)
            let dispatch = try XCTUnwrap(owner.dispatch)
            let sent = await broadcast.dispatch(using: dispatch, broadcaster: sender)
            let result = try XCTUnwrap(sent)

            let interruption = await bridge.interruptNativeApproval(handle: execution.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                                                                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier)
            XCTAssertEqual(interruption, .responseReady)
            let delivered = try await deliveredAuthority(execution.handle)
            XCTAssertEqual(delivered.response as NSDictionary, owner.recoveryResponse.json(messages: .testingEnglish) as NSDictionary)
            let acknowledged = await bridge.acknowledgeResponse(handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker)
            XCTAssertEqual(acknowledged, .persisted)
            let writer = removalStore(configureIO: { io in
                let replace = io.replace
                io.replace = { data, url in
                    if journalUnavailable && url == journal { throw Failure.injectedWrite }
                    try replace(data, url)
                }
            })
            guard case .finished(.persisted) = writer.execution.attemptCompletion(permit: owner.permit, result: result) else {
                return XCTFail("The broadcaster must preserve the RPC outcome after interruption")
            }

            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            await bridge.performMaintenance(profileIdentifier: nil)
            let repeated = try await deliveredAuthority(execution.handle)
            XCTAssertEqual(repeated.response as NSDictionary, delivered.response as NSDictionary)
            let rows = try nonceReservations(in: Data(contentsOf: journal))
            let row = try XCTUnwrap(rows.first { $0["requestID"] as? Int == execution.handle.id })
            XCTAssertEqual(row["phase"] as? String, rejected ? "rejected" : "accepted")
            try checkpoint.write(to: defaultProfileURL, options: .atomic)
            let recovered = try await deliveredAuthority(execution.handle)
            let final = try XCTUnwrap(result.response(for: owner.permit))
            XCTAssertEqual(recovered.response as NSDictionary, final.json(messages: .testingEnglish) as NSDictionary)
            XCTAssertEqual(sender.calls, 1)
            XCTAssertNil(dispatch.consume())
        }
    }

    @MainActor
    func testOrphanedNativeBroadcastPreservesRecoveryResponse() async throws {
        let execution = try await makeExecutableNativePermit(id: 722)

        let recovery = execution.permit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        execution.permit.releaseLease()
        let observer = makeBridge(clock: { [clock = clock!] in clock.date })
        let delivered = try responseJSON(await observer.prepareResponseDelivery(
            handle: execution.handle, configurationKey: execution.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual(delivered["approvalCommitted"] as? Bool, true)
        XCTAssertEqual(delivered as NSDictionary, recovery.json(messages: .testingEnglish) as NSDictionary)
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.transactionSubmissionUnknownCode)
    }

    func testClearingNativeDeliveryCannotTransferAnActiveClaim() async throws {
        let fixture = try makeFixture(id: 723, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        _ = try await recordNativeDelivery(handle: admission.handle)
        guard case .claimed(let claimed) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        ), case .found(let snapshot) = await bridge.load(handle: admission.handle) else {
            return XCTFail("Expected active native claim")
        }
        defer { claimed.releaseUnapproved() }
        let receipt = try XCTUnwrap(snapshot.nativeDeliveryReceipt)
        let cleared = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
            runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
        )
        XCTAssertEqual(cleared, .ownershipLost)
        let competing = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        )
        XCTAssertEqual(competing, .executing)
        let interrupted = await bridge.interruptNativeApproval(
            handle: admission.handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
            runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier
        )
        XCTAssertEqual(interrupted, .interrupted)
        let received = try responseJSON(await bridge.prepareResponseDelivery(
            handle: admission.handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((received["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])
    }

    private func firstStoredNativeApproval(_ state: String) throws -> [String: Any] {
        let payload = try firstStoredState(state)
        let approval = try XCTUnwrap(payload["approval"] as? [String: Any])
        let native = try XCTUnwrap(
            approval["native"] as? [String: Any]
        )
        return try XCTUnwrap(native["_0"] as? [String: Any])
    }
}

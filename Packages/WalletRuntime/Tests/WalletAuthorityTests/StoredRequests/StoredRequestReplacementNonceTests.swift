import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestReplacementNonceTests: StoredRequestTestCase {
    @MainActor
    func testFailedClaimAndCheckpointRecoveryPreserveTheReviewedNonce() async throws {
        let fixture = try makeTransactionFixture(id: 76_280)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let profile = try PropertyListDecoder().decode(ExtensionRequestProfile.State.self, from: Data(contentsOf: defaultProfileURL))
        var record = try XCTUnwrap(profile.records.first)
        let original = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x5")
        let updated = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x6")
        let approval = ExtensionRequestProfile.Record.ClaimedApproval.ordinary(deadline: fixture.request.admissionDeadline)
        XCTAssertTrue(record.claim(id: UUID(), approval: approval))
        XCTAssertTrue(record.returnToReview(replacementNonce: ReplacementNonce(consent: original)))
        let id = UUID()
        var review = try Self.popupNonceReview(updated)
        review.catalogDigest = nil
        XCTAssertFalse(record.claim(id: id, approval: approval, transactionReview: review))
        XCTAssertEqual(record.phase, .queued)
        XCTAssertEqual(record.replacementNonce?.nonce, "0x5")
        XCTAssertTrue(record.claim(id: id, approval: approval, transactionReview: try Self.popupNonceReview(updated)))
        let response = Data([1])
        XCTAssertTrue(record.recoverBroadcast(claimID: id, recoveryResponse: response))
        XCTAssertTrue(record.recoverBroadcast(claimID: id, recoveryResponse: response))
        XCTAssertFalse(record.recoverBroadcast(claimID: UUID(), recoveryResponse: response))
        XCTAssertFalse(record.recoverBroadcast(claimID: id, recoveryResponse: Data([2])))
        XCTAssertFalse(record.returnToReview(replacementNonce: nil))
        let encoded = try PropertyListEncoder().encode(record)
        let restored = try PropertyListDecoder().decode(ExtensionRequestProfile.Record.self, from: encoded)
        XCTAssertEqual(restored.boundReplacementNonce?.nonce, "0x5")
        XCTAssertEqual(restored.replacementNonce?.nonce, "0x6")
        XCTAssertEqual(restored.state.responseData, response)
    }

    @MainActor
    func testFirstManualPopupNonceSurvivesInterruptionBeforeConflictReturnsToReview() async throws {
        enum Interruption: CaseIterable { case beforeReservation, afterConflict, failedReturn }
        let manualNonce = "0x1234"
        guard case .authorized(let owner) = try await authorizeAutomaticNonce(manualNonce, id: 76_286) else {
            return XCTFail("Expected the competing reservation")
        }
        defer { owner.releaseLease() }
        for (index, interruption) in Interruption.allCases.enumerated() {
            let fixture = try makeTransactionFixture(id: 76_287 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: manualNonce)
            let review = try Self.popupNonceReview(consent)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
            XCTAssertTrue(claim.adoptForExecution())
            XCTAssertEqual(claim.binding, consent.binding)
            let profile = defaultProfileURL
            let failing = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
                let base = io
                io.replace = { data, url in
                    if url == profile { throw Failure.injectedWrite }
                    try base.replace(data, url)
                }
            })
            if interruption != .beforeReservation {
                let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                    action: consent.intent.action, decision: consent.decision)).get()
                let result = await failing.authorize(claim: claim, approval: approval)
                XCTAssertEqual(result, .nonceConflict)
            }
            if interruption == .failedReturn {
                let returned = await failing.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
                XCTAssertEqual(returned, .retryablePersistenceFailure)
            }
            claim.releaseUnapproved()
            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await restarted.load(handle: handle),
                  case .queued(_, .unowned) = recovered.state, let binding = recovered.requestBinding else { throw Failure.expectedValue }
            XCTAssertEqual(binding.replacementNonce?.nonce, manualNonce)
            XCTAssertNotEqual(binding, consent.binding)
            XCTAssertFalse(claim.adoptForExecution())
            let rejected = await restarted.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
        }
    }

    @MainActor
    func testRestartedNonceConflictRestoresOnlyTheReviewedReplacement() async throws {
        let nonce = "0xfffffffffffffffe"
        guard case .authorized(let other) = try await authorizeAutomaticNonce(nonce, id: 76_281) else {
            return XCTFail("Expected a conflicting reservation")
        }
        defer { other.releaseLease() }
        let fixture = try makeTransactionFixture(id: 76_282)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: nonce)
        guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: consent) else { throw Failure.expectedValue }
        XCTAssertTrue(claim.adoptForExecution())
        let oldApproval = try consent.resolve(context: approvalResolutionContextForTesting(
            action: consent.intent.action, decision: consent.decision)).get()
        let conflict = await bridge.authorize(claim: claim, approval: oldApproval)
        XCTAssertEqual(conflict, .nonceConflict)
        let writer = makeBridge(clock: { [clock = clock!] in clock.date }, configureIO: { io in
            let base = io
            io.replace = { data, url in
                try base.replace(data, url)
                throw Failure.injectedWrite
            }
        })
        let returned = await writer.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        XCTAssertFalse(consent.authorizationIsAvailable)
        other.releaseLease()

        let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let restored) = await restarted.load(handle: handle),
              case .queued = restored.state, let binding = restored.requestBinding else { throw Failure.expectedValue }
        XCTAssertEqual(binding.replacementNonce?.nonce, nonce)
        XCTAssertNotEqual(restored.requestBinding, original.requestBinding)
        XCTAssertEqual(restored.nativeDeliveryReceipt, original.nativeDeliveryReceipt)
        XCTAssertEqual(restored.request?.admissionDeadline, original.request?.admissionDeadline)
        let repeatedClaim = await restarted.claimNativeExecution(consent: consent)
        XCTAssertEqual(repeatedClaim, .reviewRequired)
        let otherOldConsent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: nonce)
        let staleClaim = await restarted.claimNativeExecution(consent: otherOldConsent)
        XCTAssertEqual(staleClaim, .ownershipLost)
        let account = try XCTUnwrap(binding.request.authorizedAccount)
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        let processor = requestProcessorForTesting()
        guard case .approval(let intent) = await processor.prepare(binding, catalog: catalog) else { throw Failure.expectedValue }
        let review = NativeApprovalReview(intent: intent, clock: { [clock = clock!] in clock.date }, receipt: restored.nativeDeliveryReceipt)
        guard case .approveTransaction(let action) = review.action else { throw Failure.expectedValue }
        XCTAssertTrue(review.isRetryingReplacementTransaction)
        XCTAssertEqual(action.transaction.nonce, nonce)
        XCTAssertFalse(action.transaction.nonceIsAutomatic)

        let network = EthereumNetwork(chainId: action.chain.chainId, name: action.chain.name, symbol: action.chain.symbol,
            nativeCurrencyDecimals: action.chain.nativeCurrencyDecimals,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let changed = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        guard case .immediate(.failure) = await changed.prepare(binding, catalog: catalog) else {
            return XCTFail("The explicit replacement was accepted on a different endpoint")
        }
        let fresh = try Self.reviewedConsent(restored, approvedAt: clock.date)
        guard case .claimed(let newClaim) = await restarted.claimNativeExecution(consent: fresh) else { throw Failure.expectedValue }
        XCTAssertTrue(newClaim.adoptForExecution())
        let stale = await restarted.authorize(claim: newClaim, approval: oldApproval)
        XCTAssertEqual(stale, .ownershipLost)
        let approval = try fresh.resolve(context: approvalResolutionContextForTesting(action: fresh.intent.action, decision: fresh.decision)).get()
        guard case .authorized(let permit) = await restarted.authorize(claim: newClaim, approval: approval),
              permit.consumeExecution(), let result = ApprovedCompletion.failure(.userRejected, permit: permit) else { throw Failure.expectedValue }
        let complete = await restarted.complete(permit: permit, result: result)
        XCTAssertEqual(complete, .persisted)
        let repeated = await restarted.complete(permit: permit, result: result)
        XCTAssertEqual(repeated, .persisted)
        let records = try XCTUnwrap(storedProfile()["records"] as? [[String: Any]])
        XCTAssertNil(try XCTUnwrap(records.first { $0["id"] as? Int == handle.id })["replacementNonce"])
    }

    @MainActor
    func testLaterReviewReturnsWithTheLatestNonceChoice() async throws {
        let fixture = try makeTransactionFixture(id: 76_283)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let choices: [(manual: String?, automatic: String?, afterConflict: Bool)] = [
            ("0x11", nil, true), ("0x12", nil, false), (nil, "0x19", false)
        ]
        for choice in choices {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
                automaticNonce: choice.automatic, manualNonce: choice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let returned = await bridge.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: choice.afterConflict)
            XCTAssertEqual(returned, .persisted)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let reopened) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(reopened.requestBinding?.replacementNonce?.nonce, choice.manual)
        }
    }

    func testMalformedReplacementNonceIsUnavailableAndPreservesStoredRequest() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        for (nonce, digestBytes) in [("0x00", 32), ("0x1", 31)] {
            try mutateFirstStoredRecord { record in
                record["replacementNonce"] = ["nonce": nonce, "networkDigest": Data(repeating: 0, count: digestBytes)]
            }
            let before = try Data(contentsOf: defaultProfileURL)
            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .unavailable = await restarted.load(handle: handle) else {
                return XCTFail("A malformed replacement draft produced a review")
            }
            XCTAssertEqual(try Data(contentsOf: defaultProfileURL), before)
        }
    }

    @MainActor
    func testCancelledPopupCannotClearALaterClaimWithTheSameNonce() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        let nonce = "0x11"
        func popupClaim() async throws -> (ExtensionBridge.ApprovalClaim, ReviewConsent) {
            guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: nonce)
            let review = try Self.popupNonceReview(consent)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
            XCTAssertTrue(claim.adoptForExecution())
            return (claim, consent)
        }
        let (cancelled, _) = try await popupClaim()
        let released = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(released, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let reset) = await bridge.load(handle: handle), let binding = reset.requestBinding else { throw Failure.expectedValue }
        XCTAssertNil(binding.replacementNonce)

        let (next, consent) = try await popupClaim()
        let owned = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(owned, .ownershipLost)
        let returned = await bridge.returnToReview(claim: next, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        let stale = await bridge.abandon(claim: cancelled, discardPopupNonce: true)
        XCTAssertEqual(stale, .ownershipLost)
        guard case .found(let pending) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        XCTAssertEqual(pending.requestBinding?.replacementNonce?.nonce, nonce)
    }

    @MainActor
    func testInterruptedPopupDraftRebuildsOnAChangedEndpoint() async throws {
        let fixture = try makeTransactionFixture(id: 76_284)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let snapshot) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date, manualNonce: "0x11")
        let review = try Self.popupNonceReview(consent)
        let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: review))
        XCTAssertTrue(claim.adoptForExecution())

        let url = defaultProfileURL
        let failing = removalStore(configureIO: { io in
            let replace = io.replace
            io.replace = { data, destination in
                if destination == url { throw Failure.injectedWrite }
                try replace(data, destination)
            }
        })
        XCTAssertEqual(failing.execution.abandon(claim: claim, discardPopupNonce: true), .retryablePersistenceFailure)
        claim.releaseUnapproved()
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
              let account = binding.request.authorizedAccount else { throw Failure.expectedValue }
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        guard case .approval(let original) = await requestProcessorForTesting().prepare(binding, catalog: catalog),
              case .approveTransaction(let originalAction) = original.action else { throw Failure.expectedValue }
        XCTAssertEqual(originalAction.transaction.nonce, "0x11")

        let changedCatalog = WalletReviewCatalog(identity: .init(generation: UUID(), catalogData: catalog.identity.catalogData),
                                                 orderedAccounts: catalog.orderedAccounts)
        guard case .approval(let rebuilt) = await requestProcessorForTesting().prepare(binding, catalog: changedCatalog),
              case .approveTransaction(let freshAction) = rebuilt.action else { throw Failure.expectedValue }
        XCTAssertNil(freshAction.transaction.nonce)

        let network = EthereumNetwork(chainId: originalAction.chain.chainId, name: "Updated", symbol: originalAction.chain.symbol,
            nativeCurrencyDecimals: originalAction.chain.nativeCurrencyDecimals,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        guard case .approval(let fresh) = await processor.prepare(binding, catalog: catalog),
              case .approveTransaction(let action) = fresh.action else { return XCTFail("A draft must allow a fresh review on the new RPC") }
        XCTAssertNil(action.transaction.nonce)
        XCTAssertFalse(NativeApprovalReview(intent: fresh).isRetryingReplacementTransaction)
    }

    @MainActor
    func testRetryingConfirmedNonceSurvivesAnInterruptedOrCancelledPopupClaim() async throws {
        let fixture = try makeTransactionFixture(id: 76_292)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
        let first = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(consent)))
        XCTAssertTrue(first.adoptForExecution())
        let conflict = await bridge.returnToReview(claim: first, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(conflict, .persisted)
        let retries: [(manual: String?, automatic: String?, cancel: Bool)] = [
            ("0x11", nil, false), ("0x11", nil, true), ("0x12", nil, true), (nil, "0x19", true)
        ]
        for retryChoice in retries {
            guard case .found(let confirmed) = await bridge.load(handle: handle), let binding = confirmed.requestBinding,
                  let saved = binding.replacementNonce else { throw Failure.expectedValue }
            XCTAssertNil(saved.popupDraft)
            let retry = try Self.reviewedConsent(confirmed, approvedAt: clock.date,
                automaticNonce: retryChoice.automatic, manualNonce: retryChoice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(retry)))
            XCTAssertTrue(claim.adoptForExecution())
            if retryChoice.cancel {
                let released = await bridge.abandon(claim: claim, discardPopupNonce: true)
                XCTAssertEqual(released, .persisted)
            } else {
                claim.releaseUnapproved()
            }
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            XCTAssertEqual(recovered.requestBinding?.replacementNonce, saved)
        }
    }

    @MainActor
    func testNativeRetryPreparesReplacementAgainWhenItsOriginalEndpointReturns() async throws {
        let fixture = try makeTransactionFixture(id: 76_299)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let consent = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
        let claim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(consent)))
        XCTAssertTrue(claim.adoptForExecution())
        let returned = await bridge.returnToReview(claim: claim, consent: consent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)
        _ = try await recordNativeDelivery(handle: handle)
        guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
              let receipt = pending.nativeDeliveryReceipt, let account = binding.request.authorizedAccount else { throw Failure.expectedValue }

        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
        let original = requestProcessorForTesting()
        let network = EthereumNetwork(chainId: 1, name: "Changed RPC", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
        let changed = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
        let outage = LockedTestValue(true)
        let failures = LockedTestValue(0)
        let url = defaultProfileURL
        let testClock = try XCTUnwrap(clock)
        let writer = makeBridge(clock: { testClock.date }, configureIO: { io in
            let replace = io.replace
            io.replace = { data, destination in
                if destination == url, outage.value { failures.increment(); throw Failure.injectedWrite }
                try replace(data, destination)
            }
        })
        let restored = LockedTestValue(false)
        var preparations = 0
        let coordinator = NativeApprovalCoordinator(handle: handle, nativeDeliveryNonce: pending.nativeDeliveryNonce, store: writer,
            environment: nativeApprovalEnvironmentForTesting(now: { testClock.date }, authorityID: NativeApprovalTestAuthorization.authorityID,
                wait: { _ in await Task.yield() }, prepare: { current, _ in
                    XCTAssertEqual(current, binding)
                    preparations += 1
                    return await (restored.value ? original : changed).prepare(current, catalog: catalog)
                }))
        coordinator.start(nativeDeliveryOwner: receipt.owner)
        guard await expectEventually({ coordinator.isAwaitingAuthentication }) else { return }
        coordinator.resumeAfterAuthentication(authorization: NativeApprovalTestAuthorization.accessSession())
        guard await expectEventually({ coordinator.requiresExplicitReviewRetry }) else { return }
        XCTAssertEqual(failures.value, 1)
        restored.value = true
        outage.value = false
        coordinator.retryRecovery()
        guard await expectEventually({ coordinator.phase == .reviewing }),
              case .approval(let review) = coordinator.currentPresentation?.presentation,
              case .approveTransaction(let action) = review.action else { return XCTFail("Expected the restored replacement review") }
        XCTAssertEqual(action.transaction.nonce, "0x11")
        XCTAssertEqual(preparations, 2)
    }

    @MainActor
    func testImmediateReplacementRejectionRequiresItsOriginalBinding() async throws {
        for (index, native) in [false, true].enumerated() {
            let fixture = try makeTransactionFixture(id: 76_296 + index)
            let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
            guard case .found(let initial) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
            let manual = try Self.reviewedConsent(initial, approvedAt: clock.date, manualNonce: "0x11")
            let first = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(first.adoptForExecution())
            let saved = await bridge.returnToReview(claim: first, consent: manual, preservingReplacementNonce: true)
            XCTAssertEqual(saved, .persisted)
            if native { _ = try await recordNativeDelivery(handle: handle) }
            guard case .found(let pending) = await bridge.load(handle: handle), let binding = pending.requestBinding,
                  let account = binding.request.authorizedAccount else { throw Failure.expectedValue }
            let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [account.specificAccount])
            let network = EthereumNetwork(chainId: 1, name: "Changed", symbol: "ETH", nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://changed.example")!), isTestnet: false, mightShowPrice: false, explorer: nil)
            let processor = requestProcessorForTesting(ethereumNetworkResolver: { _ in .resolved(.init(network: network, source: .custom)) })
            guard case .immediate(let stale) = await processor.prepare(binding, catalog: catalog) else { throw Failure.expectedValue }
            let automatic = try Self.reviewedConsent(pending, approvedAt: clock.date, automaticNonce: "0x12", nativeReceipt: pending.nativeDeliveryReceipt)
            let freshClaim: ExtensionBridge.ApprovalClaim
            if native {
                guard case .claimed(let claim) = await bridge.claimNativeExecution(consent: automatic) else { throw Failure.expectedValue }
                freshClaim = claim
            } else {
                freshClaim = try approvalClaim(await bridge.claim(handle: handle, transactionReview: Self.popupNonceReview(automatic)))
            }
            XCTAssertTrue(freshClaim.adoptForExecution())
            let reset = await bridge.returnToReview(claim: freshClaim, consent: automatic)
            XCTAssertEqual(reset, .persisted)
            let result: ExtensionBridge.StoreMutationResult
            if native {
                let receipt = try XCTUnwrap(pending.nativeDeliveryReceipt)
                result = await bridge.completeNativeImmediate(handle: handle, nativeDeliveryNonce: receipt.nativeDeliveryNonce,
                    runtimeInstanceIdentifier: receipt.owner.runtimeInstanceIdentifier, expectedBinding: binding, resolution: stale)
            } else {
                result = await bridge.completeImmediate(handle: handle, expectedBinding: binding, resolution: stale)
            }
            XCTAssertEqual(result, .ownershipLost)
            guard case .found(let current) = await bridge.load(handle: handle), case .queued = current.state,
                  let currentBinding = current.requestBinding,
                  case .approval = await processor.prepare(currentBinding, catalog: catalog) else {
                return XCTFail("A superseded replacement rejection must leave the new review usable")
            }
        }
    }

    @MainActor
    func testInterruptedAuthorizedPopupRecoversItsLatestNonceChoice() async throws {
        try await verifyRecoveredNonceChoice(abandonPermit: false)
    }

    @MainActor
    func testAbandoningAuthorizedPopupPersistsItsLatestNonceChoice() async throws {
        try await verifyRecoveredNonceChoice(abandonPermit: true)
    }

    @MainActor
    func testReclaimingAPopupRequestDoesNotReviveItsAbandonedNonce() async throws {
        for (index, sameProfile) in [true, false].enumerated() {
            let id = 76_270 + index * 3
            let owner = try makeTransactionFixture(id: id)
            let handle = try accepted(await bridge.enqueue(ingress: owner.ingress, profileIdentifier: nil)).handle
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            let original = try await reviewedExecution(claim, automaticNonce: sameProfile ? "0x0" : nil)
            if sameProfile {
                let abandoned = await bridge.abandon(permit: original.permit)
                XCTAssertEqual(abandoned, .persisted)
            } else {
                original.releaseLease()
            }

            let restarted = makeBridge(clock: { [clock = clock!] in clock.date })
            let retry = try approvalClaim(await restarted.claim(handle: handle))
            XCTAssertTrue(retry.adoptForExecution())
            let retryApproval = try reviewedApproval(retry, automaticNonce: "0x1")

            let profile: UUID? = sameProfile ? nil : UUID()
            let other = try makeTransactionFixture(id: id + 1, profileIdentifier: profile)
            let otherHandle = try accepted(await restarted.enqueue(ingress: other.ingress, profileIdentifier: profile)).handle
            let otherClaim = try approvalClaim(await restarted.claim(handle: otherHandle))
            XCTAssertTrue(otherClaim.adoptForExecution())
            let reuse = try reviewedApproval(otherClaim, automaticNonce: sameProfile ? nil : "0x0")
            guard case .authorized(let reusedPermit) = await restarted.authorize(claim: otherClaim, approval: reuse) else {
                return XCTFail("The new claim blocked the previous claim's nonce")
            }
            defer { reusedPermit.releaseLease() }
            guard case .authorized(let retryPermit) = await restarted.authorize(claim: retry, approval: retryApproval) else {
                return XCTFail("The new claim could not reserve its own nonce")
            }
            defer { retryPermit.releaseLease() }
            let conflict = try await authorizeAutomaticNonce("0x1", id: id + 2)
            XCTAssertEqual(conflict, .nonceConflict)
        }
    }

    @MainActor
    private func verifyRecoveredNonceChoice(abandonPermit: Bool) async throws {
        let fixture = try makeTransactionFixture(id: 76_285)
        let handle = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil)).handle
        guard case .found(let original) = await bridge.load(handle: handle) else { throw Failure.expectedValue }
        let originalConsent = try Self.reviewedConsent(original, approvedAt: clock.date, manualNonce: "0x11")
        let first = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertTrue(first.adoptForExecution())
        let returned = await bridge.returnToReview(claim: first, consent: originalConsent, preservingReplacementNonce: true)
        XCTAssertEqual(returned, .persisted)

        let choices: [(manual: String?, automatic: String?)] = [("0x12", nil), (nil, "0x19")]
        for choice in choices {
            guard case .found(let snapshot) = await bridge.load(handle: handle),
                  snapshot.requestBinding?.replacementNonce != nil else { throw Failure.expectedValue }
            let consent = try Self.reviewedConsent(snapshot, approvedAt: clock.date,
                automaticNonce: choice.automatic, manualNonce: choice.manual)
            let claim = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(claim.adoptForExecution())
            let approval = try consent.resolve(context: approvalResolutionContextForTesting(
                action: consent.intent.action, decision: consent.decision)).get()
            guard case .authorized(let permit) = await bridge.authorize(claim: claim, approval: approval),
                  permit.consumeExecution() else { throw Failure.expectedValue }
            _ = try await preparedBroadcastForTesting(permit: permit, clock: { [clock = clock!] in clock.date })
            if abandonPermit {
                let result = await bridge.abandon(permit: permit)
                XCTAssertEqual(result, .persisted)
            } else {
                permit.releaseLease()
            }

            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let recovered) = await bridge.load(handle: handle),
                  case .queued(_, .unowned) = recovered.state, let binding = recovered.requestBinding else { throw Failure.expectedValue }
            XCTAssertEqual(binding.replacementNonce?.nonce, choice.manual)
            XCTAssertNotEqual(recovered.requestBinding, snapshot.requestBinding)
            XCTAssertFalse(consent.authorizationIsAvailable)
            let fresh = try approvalClaim(await bridge.claim(handle: handle))
            XCTAssertTrue(fresh.adoptForExecution())
            let stale = await bridge.authorize(claim: fresh, approval: approval)
            XCTAssertEqual(stale, .ownershipLost)
            let abandoned = await bridge.abandon(claim: fresh)
            XCTAssertEqual(abandoned, .persisted)
        }
    }

    @MainActor
    private static func popupNonceReview(_ consent: ReviewConsent) throws -> ExtensionBridge.TransactionNonceReview {
        guard case .transaction(let execution) = consent.decision else { throw Failure.expectedValue }
        let review = execution.review
        let catalog = WalletReviewCatalog(identity: .init(generation: nil, catalogData: Data()), orderedAccounts: [review.approvedAccount.specificAccount])
        return (consent.binding, review, try XCTUnwrap(ReplacementNonce.catalogDigest(catalog)))
    }
}

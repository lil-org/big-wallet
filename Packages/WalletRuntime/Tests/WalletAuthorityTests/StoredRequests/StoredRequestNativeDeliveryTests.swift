import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestNativeDeliveryTests: StoredRequestTestCase {
    func testNativeDeliveryReceiptIsIdempotentOwnedAndClearedAtCompletion() async throws {
        let fixture = try makeFixture(id: 82, name: "requestAccounts")
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let firstRuntime = UUID()
        let secondRuntime = UUID()
        let owner = try XCTUnwrap(NativeDeliveryOwner(
            runtimeInstanceIdentifier: firstRuntime,
            processIdentifier: 42,
            processStartDate: clock.date,
            bundleURL: URL(
                fileURLWithPath:
                    "/Applications/Big Wallet.app/Contents/Helpers/Big Wallet.app"
            ),
            marketingVersion: "1.0.99",
            buildVersion: "148"
        ))

        let firstRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(firstRecord, .persisted)
        let duplicateRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: owner
        )
        XCTAssertEqual(duplicateRecord, .persisted)
        let conflictingRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: secondRuntime)
        )
        XCTAssertEqual(conflictingRecord, .ownershipLost)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let owned) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected owned delivery") }
        XCTAssertEqual(
            owned.nativeDeliveryReceipt,
            .init(
                nativeDeliveryNonce: admission.nativeDeliveryNonce,
                owner: owner
            )
        )
        guard case .executing = await bridge.claim(handle: admission.handle) else {
            return XCTFail("Native receipt must exclude popup claims")
        }
        let conflictingClear = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: secondRuntime
        )
        XCTAssertEqual(conflictingClear, .ownershipLost)
        let clear = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(clear, .persisted)
        let secondRecord = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: secondRuntime)
        )
        XCTAssertEqual(secondRecord, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let deliveredSnapshot) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected delivery after restart") }
        XCTAssertNil(deliveredSnapshot.nativeApproval)
        XCTAssertNil(deliveredSnapshot.nativeExecutionContext)
        XCTAssertFalse(deliveredSnapshot.hasActiveExecution)
        XCTAssertEqual(
            deliveredSnapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier,
            secondRuntime
        )
        guard case .claimed(let claim) = await claimDeliveredNativeExecution(
            in: bridge, handle: admission.handle, approvedAt: clock.date
        ) else { return XCTFail("Expected native claim after fresh approval") }
        XCTAssertTrue(claim.adoptForExecution())
        let completion = await bridge.complete(
            claim: claim,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let completed) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected completed delivery") }
        XCTAssertEqual(completed.phase, .responded)
        XCTAssertNil(completed.nativeDeliveryReceipt)
    }

    func testNativeDeliveryReceiptRequiresOwnerMetadata() throws {
        let receipt = NativeDeliveryReceipt(
            nativeDeliveryNonce: .init(value: UUID()),
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        let data = try JSONEncoder().encode(receipt)
        XCTAssertEqual(
            try JSONDecoder().decode(NativeDeliveryReceipt.self, from: data),
            receipt
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        for owner: Any? in [nil, NSNull()] {
            object["owner"] = owner
            XCTAssertThrowsError(try JSONDecoder().decode(
                NativeDeliveryReceipt.self,
                from: JSONSerialization.data(withJSONObject: object)
            ))
        }
    }

    func testMalformedReceiptOwnerIsUnavailableWithoutOverwriting() async throws {
        let admission = try accepted(await bridge.enqueue(
            ingress: makeFixture(id: 735).ingress,
            profileIdentifier: nil
        ))
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        XCTAssertEqual(recorded, .persisted)
        let original = try Data(contentsOf: defaultProfileURL)
        let invalidOwners: [Any?] = [
            nil,
            "invalid owner",
            [
                "bundlePath": "/not-an-app",
                "marketingVersion": "1.0.99",
                "buildVersion": "148",
            ],
        ]
        for owner in invalidOwners {
            try original.write(to: defaultProfileURL, options: .atomic)
            try mutateFirstStoredState("pending") { pending in
                var approval = try XCTUnwrap(pending["approval"] as? [String: Any])
                var delivered = try XCTUnwrap(approval["delivered"] as? [String: Any])
                var receipt = try XCTUnwrap(delivered["_0"] as? [String: Any])
                receipt["owner"] = owner
                delivered["_0"] = receipt
                approval["delivered"] = delivered
                pending["approval"] = approval
            }
            try await assertStoredProfileUnavailableAndUnchanged()
        }
    }

    func testNativeDeliveryReceiptClearsWhenPendingRequestExpires() async throws {
        let deadline = clock.date.addingTimeInterval(30)
        let fixture = try makeFixture(
            id: 83,
            admissionDeadline: deadline
        )
        let admission = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        ))
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: UUID())
        )
        XCTAssertEqual(recorded, .persisted)

        clock.setDate(deadline)
        guard case .found(let expired) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected retained expiration response") }
        XCTAssertEqual(expired.phase, .responded)
        XCTAssertNil(expired.nativeDeliveryReceipt)
    }

    func testNativeDeliveryReceiptVerifiesAmbiguousWrites() async throws {
        final class WriteControl: Sendable {
            let baseIO: ExtensionRequestStoreFiles.IO
            init(baseIO: ExtensionRequestStoreFiles.IO) { self.baseIO = baseIO }
            let throwsRemaining = LockedTestValue(0)

            func write(_ data: Data, to url: URL) throws {
                try baseIO.replace(data, url)
                let fail = url.pathExtension == "state" && throwsRemaining.withValue { remaining in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw Failure.injectedWrite }
            }
        }
        let writes = WriteControl(baseIO: .live(directoryBoundary: rootURL))
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { try writes.write($0, to: $1) }
            }
        )
        let admission = try accepted(await bridge.enqueue(
            ingress: try makeFixture(id: 84).ingress,
            profileIdentifier: nil
        ))
        let runtime = UUID()

        writes.throwsRemaining.value = 1
        let recorded = await bridge.recordNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: runtime)
        )
        XCTAssertEqual(recorded, .persisted)

        writes.throwsRemaining.value = 1
        let cleared = await bridge.clearNativeDeliveryReceipt(
            handle: admission.handle,
            nativeDeliveryNonce: admission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: runtime
        )
        XCTAssertEqual(cleared, .persisted)
        guard case .found(let snapshot) = await bridge.load(
            handle: admission.handle
        ) else { return XCTFail("Expected retained admission") }
        XCTAssertNil(snapshot.nativeDeliveryReceipt)
    }

    func testNativeDeliveryOwnerFencesMutations() async throws {
        let firstRuntime = UUID()
        let wrongRuntime = UUID()
        let wrongNonce = NativeDeliveryNonce(value: UUID())

        let claimFixture = try makeFixture(id: 85, name: "requestAccounts")
        let claimAdmission = try accepted(await bridge.enqueue(
            ingress: claimFixture.ingress,
            profileIdentifier: nil
        ))
        let unownedClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let unownedClaim = await bridge.claimNativeExecution(consent: unownedClaimConsent)
        XCTAssertEqual(unownedClaim, .ownershipLost)
        let recordedClaim = await bridge.recordNativeDeliveryReceipt(
            handle: claimAdmission.handle,
            nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedClaim, .persisted)
        let wrongNonceClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: wrongNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let wrongNonceClaim = await bridge.claimNativeExecution(consent: wrongNonceClaimConsent)
        XCTAssertEqual(wrongNonceClaim, .ownershipLost)
        let wrongOwnerClaimConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: wrongRuntime))
        )
        let wrongOwnerClaim = await bridge.claimNativeExecution(consent: wrongOwnerClaimConsent)
        XCTAssertEqual(wrongOwnerClaim, .ownershipLost)
        let claimResultConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let claimResult = await bridge.claimNativeExecution(consent: claimResultConsent)
        guard case .claimed(let nativeClaim) = claimResult else { return XCTFail("Expected native claim") }
        defer { nativeClaim.releaseUnapproved() }
        guard case .found(let claimedSnapshot) = await bridge.load(
            handle: claimAdmission.handle
        ) else { return XCTFail("Expected claimed execution") }
        XCTAssertNotNil(claimedSnapshot.nativeApproval)
        XCTAssertEqual(
            claimedSnapshot.nativeDeliveryReceipt?.owner.runtimeInstanceIdentifier,
            firstRuntime
        )

        let completeFixture = try makeFixture(id: 86)
        let completeAdmission = try accepted(await bridge.enqueue(
            ingress: completeFixture.ingress,
            profileIdentifier: nil
        ))
        let recordedCompletion = await bridge.recordNativeDeliveryReceipt(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedCompletion, .persisted)
        let ownerlessCompletion = await bridge.completeImmediate(
            handle: completeAdmission.handle,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(ownerlessCompletion, .ownershipLost)
        let wrongNonceCompletion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: wrongNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(wrongNonceCompletion, .ownershipLost)
        let wrongOwnerCompletion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: wrongRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(wrongOwnerCompletion, .ownershipLost)
        let completion = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .found(let completedSnapshot) = await bridge.load(
            handle: completeAdmission.handle
        ) else { return XCTFail("Expected completed delivery") }
        XCTAssertEqual(completedSnapshot.phase, .responded)
        XCTAssertNil(completedSnapshot.nativeDeliveryReceipt)

        let rejectFixture = try makeFixture(id: 87)
        let rejectAdmission = try accepted(await bridge.enqueue(
            ingress: rejectFixture.ingress,
            profileIdentifier: nil
        ))
        let recordedRejection = await bridge.recordNativeDeliveryReceipt(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(recordedRejection, .persisted)
        let ownerlessRejection = await bridge.reject(
            handle: rejectAdmission.handle
        )
        XCTAssertEqual(ownerlessRejection, .ownershipLost)
        let wrongNonceRejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: wrongNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(wrongNonceRejection, .ownershipLost)
        let wrongOwnerRejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: wrongRuntime
        )
        XCTAssertEqual(wrongOwnerRejection, .ownershipLost)
        let rejection = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(rejection, .persisted)
        guard case .found(let rejectedSnapshot) = await bridge.load(
            handle: rejectAdmission.handle
        ) else { return XCTFail("Expected rejected delivery") }
        XCTAssertEqual(rejectedSnapshot.phase, .responded)
        XCTAssertNil(rejectedSnapshot.nativeDeliveryReceipt)
    }

    func testNativeDeliveryOwnerMutationsVerifyAmbiguousWrites() async throws {
        final class WriteControl: Sendable {
            let baseIO: ExtensionRequestStoreFiles.IO
            init(baseIO: ExtensionRequestStoreFiles.IO) { self.baseIO = baseIO }
            let throwsRemaining = LockedTestValue(0)

            func write(_ data: Data, to url: URL) throws {
                try baseIO.replace(data, url)
                let fail = url.pathExtension == "state" && throwsRemaining.withValue { remaining in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw Failure.injectedWrite }
            }
        }
        let writes = WriteControl(baseIO: .live(directoryBoundary: rootURL))
        bridge = makeBridge(
            clock: { [clock = clock!] in clock.date },
            configureIO: { io in
                io.replace = { try writes.write($0, to: $1) }
            }
        )
        let firstRuntime = UUID()

        let claimFixture = try makeFixture(id: 88, name: "requestAccounts")
        let claimAdmission = try accepted(await bridge.enqueue(
            ingress: claimFixture.ingress,
            profileIdentifier: nil
        ))
        let claimReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: claimAdmission.handle,
            nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(claimReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let claimResultConsent = try await nativeConsent(
            handle: claimAdmission.handle, approvedAt: clock.date,
            receipt: .init(nativeDeliveryNonce: claimAdmission.nativeDeliveryNonce, owner: storedRequestNativeOwner(runtime: firstRuntime))
        )
        let claimResult = await bridge.claimNativeExecution(consent: claimResultConsent)
        XCTAssertEqual(claimResult, .unavailable)
        let recovered = try responseJSON(await bridge.prepareResponseDelivery(
            handle: claimAdmission.handle, configurationKey: claimFixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((recovered["error"] as? [String: Any])?["message"] as? String, AuthorityMessages.testingEnglish[.approvalInterrupted])

        let completeFixture = try makeFixture(id: 89)
        let completeAdmission = try accepted(await bridge.enqueue(
            ingress: completeFixture.ingress,
            profileIdentifier: nil
        ))
        let completeReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(completeReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let completed = await bridge.completeNativeImmediate(
            handle: completeAdmission.handle,
            nativeDeliveryNonce: completeAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime,
            resolution: immediateResolution(for: completeFixture.request)
        )
        XCTAssertEqual(completed, .persisted)

        let rejectFixture = try makeFixture(id: 91)
        let rejectAdmission = try accepted(await bridge.enqueue(
            ingress: rejectFixture.ingress,
            profileIdentifier: nil
        ))
        let rejectReceipt = await bridge.recordNativeDeliveryReceipt(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            owner: storedRequestNativeOwner(runtime: firstRuntime)
        )
        XCTAssertEqual(rejectReceipt, .persisted)
        writes.throwsRemaining.value = 1
        let rejected = await bridge.rejectNativeDelivery(
            handle: rejectAdmission.handle,
            nativeDeliveryNonce: rejectAdmission.nativeDeliveryNonce,
            runtimeInstanceIdentifier: firstRuntime
        )
        XCTAssertEqual(rejected, .persisted)

    }

    #if os(macOS)
    func testNativeAgentRouteRoundTripsOnlyTheOpaqueHandle() throws {
        let handle = RequestHandle(
            id: 722,
            token: .init(value: UUID()),
            profileIdentifier: UUID()
        )
        let nativeDeliveryNonce = NativeDeliveryNonce(
            value: UUID()
        )
        let approval = NativeAgentRoute.approval(
            workflowVersion: ExtensionBridge.workflowVersion,
            handle: handle,
            nativeDeliveryNonce: nativeDeliveryNonce
        )
        XCTAssertEqual(NativeAgentRoute(url: approval.url), approval)
        XCTAssertTrue(approval.url.absoluteString.contains(
            "nativeDeliveryNonce=\(nativeDeliveryNonce.rawValue)"
        ))
        XCTAssertFalse(approval.url.absoluteString.contains("signPersonalMessage"))
        XCTAssertEqual(
            NativeAgentRoute(url: NativeAgentRoute.showWallet(
                workflowVersion: ExtensionBridge.workflowVersion
            ).url),
            .showWallet(workflowVersion: ExtensionBridge.workflowVersion)
        )
        var components = try XCTUnwrap(URLComponents(
            url: approval.url,
            resolvingAgainstBaseURL: false
        ))
        components.queryItems?.removeAll(where: {
            $0.name == "nativeDeliveryNonce"
        })
        XCTAssertNil(components.url.flatMap { NativeAgentRoute(url: $0) })
        components = try XCTUnwrap(URLComponents(
            url: approval.url,
            resolvingAgainstBaseURL: false
        ))
        components.queryItems?.append(URLQueryItem(name: "body", value: "forged"))
        XCTAssertNil(components.url.flatMap { NativeAgentRoute(url: $0) })
    }
    #endif
}

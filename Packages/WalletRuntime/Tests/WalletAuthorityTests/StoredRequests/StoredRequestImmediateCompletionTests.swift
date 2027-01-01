import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestImmediateCompletionTests: StoredRequestTestCase {
    @MainActor
    func testSlowImmediateCompletionRechecksRevokedOrChangedAuthority() async throws {
        for (index, revoke) in [true, false].enumerated() {
            let base = 61_200 + index * 10
            let host = "completion-authority-\(index).example"
            let switching = try sameChainFixture(id: base, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Immediate completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
            let original = try await removalSnapshot(host: host)
            let replacement = try sameChainFixture(id: base + 1, chainId: "0xa4b1", address: "", host: host)
            let replacementHandle: RequestHandle?
            if revoke {
                replacementHandle = nil
            } else {
                replacementHandle = try accepted(await bridge.enqueue(ingress: replacement.ingress, profileIdentifier: nil)).handle
            }
            let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
            await fulfillment(of: [entered], timeout: 2)
            let changed = expectation(description: "Authority changed during immediate resolution")
            let change = Task {
                guard case .snapshot = await completionBridge.configurationSnapshot(
                    configurationKey: switching.request.configurationKey, profileIdentifier: nil
                ) else { return XCTFail("The completion actor must remain responsive") }
                if revoke {
                    guard case .revoked = await completionBridge.revoke(
                        configurationKey: switching.request.configurationKey, provider: .ethereum,
                        attempt: attempt(for: base + 2), expected: original.version, profileIdentifier: nil
                    ) else { return XCTFail("Expected revocation during immediate resolution") }
                } else {
                    let result = await bridge.completeImmediate(handle: try XCTUnwrap(replacementHandle), resolution: .ethereumChain("0xa4b1"))
                    XCTAssertEqual(result, .persisted)
                }
                changed.fulfill()
            }
            await fulfillment(of: [changed], timeout: 2)
            gate.open()
            try await change.value
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let current = try await removalSnapshot(host: host)
            XCTAssertNotEqual(current.version, original.version)
            XCTAssertEqual(current.ethereumChainId, revoke ? "0x1" : "0xa4b1")
            XCTAssertEqual(gate.calls, 1)
        }
    }

    @MainActor
    func testSlowImmediateCompletionRechecksDeadlineAndCancellationBeforeRetry() async throws {
        for (index, cancel) in [false, true].enumerated() {
            let host = "completion-expiry-\(index).example"
            let switching = try sameChainFixture(id: 61_230 + index, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Abandoned immediate completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
            let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
            await fulfillment(of: [entered], timeout: 2)
            if cancel { pending.cancel() }
            else { clock.setDate(switching.request.admissionDeadline.addingTimeInterval(1)) }
            gate.open()
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let unchanged = try await removalSnapshot(host: host)
            XCTAssertEqual(unchanged.ethereumChainId, "0x1")
            if cancel {
                guard case .found(let snapshot) = await completionBridge.load(handle: handle) else {
                    return XCTFail("Canceled completion must preserve the pending request")
                }
                XCTAssertEqual(snapshot.phase, .queued)
                let retried = await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa"))
                XCTAssertEqual(retried, .persisted)
                let selected = try await removalSnapshot(host: host)
                XCTAssertEqual(selected.ethereumChainId, "0xa")
                XCTAssertEqual(gate.calls, 2)
            } else {
                let response = try responseJSON(await completionBridge.prepareResponseDelivery(
                    handle: handle, configurationKey: switching.request.configurationKey, document: testDocumentIdentity
                ))
                XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
                XCTAssertNil(response["result"])
                XCTAssertEqual(gate.calls, 1)
            }
        }
    }

    func testPendingImmediateCompletionRechecksReadDeadlineWithoutDuplicatingLocalReads() async throws {
        for (index, mode) in [(network: false, native: false), (network: true, native: false), (network: true, native: true)].enumerated() {
            for expiresDuringRead in [false, true] {
                let id = 61_234 + index * 2 + (expiresDuringRead ? 1 : 0)
                let host = "completion-read-\(id).example"
                let fixture = try sameChainFixture(id: id, chainId: "0xa", address: "", host: host)
                let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
                let owner = storedRequestNativeOwner()
                if mode.native {
                    let receipt = await bridge.recordNativeDeliveryReceipt(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: owner
                    )
                    XCTAssertEqual(receipt, .persisted)
                }
                let expectedReads = mode.network ? 2 : 1
                let profileReads = LockedTestValue(0)
                let ledgerReads = LockedTestValue(0)
                let target = defaultProfileURL
                let ledger = rootURL.appendingPathComponent("wallet-authority-revocations.state")
                let deadline = fixture.request.admissionDeadline
                let testClock = try XCTUnwrap(clock)
                testClock.setDate(deadline.addingTimeInterval(-0.01))
                let writer = makeBridge(clock: { testClock.date }, configureIO: { io in
                    let readSnapshot = io.readSnapshot
                    io.readSnapshot = { url, maximumBytes in
                        let result = readSnapshot(url, maximumBytes)
                        if url == ledger { ledgerReads.increment() }
                        if url == target, profileReads.increment() == expectedReads, expiresDuringRead {
                            testClock.setDate(deadline)
                        }
                        return result
                    }
                })
                let resolution: ImmediateResolution = mode.network ? .ethereumChain("0xa") : .failure(.internalError)
                let result: ExtensionBridge.StoreMutationResult
                if mode.native {
                    result = await writer.completeNativeImmediate(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: owner.runtimeInstanceIdentifier, resolution: resolution
                    )
                } else {
                    result = await writer.completeImmediate(handle: admission.handle, resolution: resolution)
                }
                XCTAssertEqual(result, expiresDuringRead ? .ownershipLost : .persisted)
                XCTAssertEqual(profileReads.value, expectedReads)
                XCTAssertEqual(ledgerReads.value, expectedReads)
                let authority = try await removalSnapshot(host: host)
                XCTAssertEqual(authority.ethereumChainId, mode.network && !expiresDuringRead ? "0xa" : "0x1")
                let delivered = try responseJSON(await bridge.prepareResponseDelivery(
                    handle: admission.handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
                ))
                if expiresDuringRead || !mode.network {
                    XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int,
                        expiresDuringRead ? ProviderResponseError.userRejectedCode : ProviderResponseError.internalErrorCode)
                    XCTAssertNil(delivered["result"])
                } else {
                    XCTAssertTrue(delivered["result"] is NSNull)
                    XCTAssertNil(delivered["error"])
                }
            }
        }
    }

    func testLocalImmediateCompletionExpiresDuringResponseResolution() async throws {
        let fixture = try makeFixture(id: 61_246)
        let admission = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        let testClock = try XCTUnwrap(clock)
        let deadline = fixture.request.admissionDeadline
        testClock.setDate(deadline.addingTimeInterval(-0.01))
        let writer = ExtensionBridge(store: ExtensionRequestFileStore(
            rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
                clock: { testClock.date }, fileIO: approvalStoreIO(directoryBoundary: rootURL),
                resolveImmediate: { resolution, request in
                    testClock.setDate(deadline)
                    return resolution.response(for: request)
                }
            )
        ))

        let result = await writer.completeImmediate(handle: admission.handle, resolution: .failure(.internalError))
        XCTAssertEqual(result, .ownershipLost)
        let delivered = try responseJSON(await bridge.prepareResponseDelivery(
            handle: admission.handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
        ))
        XCTAssertEqual((delivered["error"] as? [String: Any])?["code"] as? Int, ProviderResponseError.userRejectedCode)
        XCTAssertNil(delivered["result"])
    }

    @MainActor
    func testSlowImmediateCompletionCannotOverwriteANewClaim() async throws {
        let host = "completion-claim.example"
        let switching = try sameChainFixture(id: 61_240, chainId: "0xa", address: "", host: host)
        let entered = expectation(description: "Unclaimed completion resolver entered")
        let gate = ImmediateCompletionGate(entered: entered)
        defer { gate.open() }
        let completionBridge = makeCompletionBridge(gate: gate)
        let handle = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil)).handle
        let pending = Task { await completionBridge.completeImmediate(handle: handle, resolution: .ethereumChain("0xa")) }
        await fulfillment(of: [entered], timeout: 2)
        let claimed = expectation(description: "Request claimed during immediate resolution")
        let claiming = Task {
            let result = await completionBridge.claim(handle: handle)
            claimed.fulfill()
            return result
        }
        await fulfillment(of: [claimed], timeout: 2)
        gate.open()
        let claim = try approvalClaim(await claiming.value)
        defer { claim.releaseUnapproved() }
        let result = await pending.value
        XCTAssertEqual(result, .ownershipLost)
        guard case .found(let snapshot) = await completionBridge.load(handle: handle) else {
            return XCTFail("Expected the claimed request to remain")
        }
        XCTAssertEqual(snapshot.phase, .approving)
        let unchanged = try await removalSnapshot(host: host)
        XCTAssertEqual(unchanged.ethereumChainId, "0x1")
        XCTAssertTrue(claim.adoptForExecution())
        let rejected = await completionBridge.complete(claim: claim, resolution: .failure(.userRejected))
        XCTAssertEqual(rejected, .persisted)
        XCTAssertEqual(gate.calls, 1)
    }

    @MainActor
    func testSlowImmediateCompletionRechecksNativeReceiptOwnership() async throws {
        for (index, nativeAtStart) in [false, true].enumerated() {
            let host = "completion-receipt-\(index).example"
            let switching = try sameChainFixture(id: 61_250 + index, chainId: "0xa", address: "", host: host)
            let entered = expectation(description: "Receipt-bound completion resolver entered")
            let gate = ImmediateCompletionGate(entered: entered)
            defer { gate.open() }
            let completionBridge = makeCompletionBridge(gate: gate)
            let admission = try accepted(await completionBridge.enqueue(ingress: switching.ingress, profileIdentifier: nil))
            let firstOwner = storedRequestNativeOwner()
            let nextOwner = storedRequestNativeOwner()
            if nativeAtStart {
                let recorded = await completionBridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: firstOwner
                )
                XCTAssertEqual(recorded, .persisted)
            }
            let pending = Task {
                if nativeAtStart {
                    return await completionBridge.completeNativeImmediate(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: firstOwner.runtimeInstanceIdentifier, resolution: .ethereumChain("0xa")
                    )
                }
                return await completionBridge.completeImmediate(handle: admission.handle, resolution: .ethereumChain("0xa"))
            }
            await fulfillment(of: [entered], timeout: 2)
            let adopted = expectation(description: "Native receipt changed during immediate resolution")
            let adoption = Task {
                if nativeAtStart {
                    let cleared = await completionBridge.clearNativeDeliveryReceipt(
                        handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                        runtimeInstanceIdentifier: firstOwner.runtimeInstanceIdentifier
                    )
                    XCTAssertEqual(cleared, .persisted)
                }
                let recorded = await completionBridge.recordNativeDeliveryReceipt(
                    handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce, owner: nextOwner
                )
                XCTAssertEqual(recorded, .persisted)
                adopted.fulfill()
            }
            await fulfillment(of: [adopted], timeout: 2)
            gate.open()
            await adoption.value
            let result = await pending.value
            XCTAssertEqual(result, .ownershipLost)
            let unchanged = try await removalSnapshot(host: host)
            XCTAssertEqual(unchanged.ethereumChainId, "0x1")
            guard case .found(let snapshot) = await completionBridge.load(handle: admission.handle) else {
                return XCTFail("Expected the new native receipt to remain")
            }
            XCTAssertEqual(snapshot.nativeDeliveryReceipt?.owner, nextOwner)
            let retried = await completionBridge.completeNativeImmediate(
                handle: admission.handle, nativeDeliveryNonce: admission.nativeDeliveryNonce,
                runtimeInstanceIdentifier: nextOwner.runtimeInstanceIdentifier, resolution: .ethereumChain("0xa")
            )
            XCTAssertEqual(retried, .persisted)
            let selected = try await removalSnapshot(host: host)
            XCTAssertEqual(selected.ethereumChainId, "0xa")
            XCTAssertEqual(gate.calls, 2)
        }
    }
}

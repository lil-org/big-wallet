import Foundation
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletAuthority
@testable import WalletFlows

final class StoredRequestPayloadTests: StoredRequestTestCase {
    @MainActor
    func testActivePayloadAndResponsesSurviveEveryPersistedState()
        async throws {
        let fixture = try makeTransactionFixture(id: 85)
        let handle = try accepted(await bridge.enqueue(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        XCTAssertEqual(
            try Data(contentsOf: defaultProfileURL).prefix(8),
            Data("bplist00".utf8)
        )
        XCTAssertEqual(
            try firstStoredBody("pending"),
            try bodyData(for: fixture.ingress)
        )
        let payload = try XCTUnwrap(firstStoredState("pending")["request"] as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["name", "provider", "admissionDeadlineMilliseconds", "authorizedAccount", "bodyData"])
        XCTAssertEqual(payload["admissionDeadlineMilliseconds"] as? Int, fixture.request.admissionDeadlineMilliseconds)
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let pending) = await bridge.load(handle: handle) else {
            return XCTFail("Expected pending request after restart")
        }
        XCTAssertEqual(pending.phase, .queued)

        let claim = try approvalClaim(await bridge.claim(handle: handle))
        XCTAssertEqual(
            try firstStoredBody("claimed"),
            try bodyData(for: fixture.ingress)
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let claimed) = await bridge.load(handle: handle) else {
            return XCTFail("Expected held claim after restart")
        }
        XCTAssertEqual(claimed.phase, .approving)
        XCTAssertNil(claimed.nativeApproval)
        XCTAssertNil(claimed.nativeExecutionContext)

        let permit = try await reviewedExecution(claim)
        let recovery = permit.recoveryResponse
        let checkpoint = await prepareReviewedBroadcast(permit, in: bridge)
        XCTAssertEqual(checkpoint, .persisted)
        let broadcast = try firstStoredState("broadcastPrepared")
        XCTAssertEqual(try firstStoredBody("broadcastPrepared"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(
            broadcast["recoveryResponse"] as? Data,
            ExtensionBridge.payloadData(recovery.json(messages: .testingEnglish), options: [.sortedKeys])
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let prepared) = await bridge.load(handle: handle) else {
            return XCTFail("Expected held broadcast after restart")
        }
        XCTAssertEqual(prepared.phase, .approving)

        let response = permit.response
        let completion = await completeReviewedExecution(permit, in: bridge)
        XCTAssertEqual(completion, .persisted)
        let completed = try firstStoredState("completed")
        XCTAssertEqual(Set(completed.keys), ["since", "response", "acknowledged"])
        XCTAssertEqual(completed["acknowledged"] as? Bool, false)
        XCTAssertEqual(
            completed["response"] as? Data,
            ExtensionBridge.payloadData(response.json(messages: .testingEnglish), options: [.sortedKeys])
        )
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let terminal) = await bridge.load(handle: handle) else {
            return XCTFail("Expected completed response after restart")
        }
        XCTAssertEqual(terminal.phase, .responded)
        XCTAssertNil(terminal.request)
        XCTAssertNil(terminal.nativeApproval)
        XCTAssertNil(terminal.nativeDeliveryReceipt)
        XCTAssertNil(terminal.nativeExecutionContext)
    }

    func testConflictingAndUnsupportedTransactionsCannotOccupyAnApprovalSlot() async throws {
        let template = try makeTransactionFixture(id: 86_099)
        var raw = template.ingress.canonicalPayload.json
        var body = try XCTUnwrap(raw["body"] as? [String: Any])
        let cases: [([String: Any], TransactionParsingError)] = [
            (["input": "0x01", "data": "0x02"], .invalidParameters),
            (["authorizationList": []], .unsupportedTransactionType),
            (["type": "0x3"], .unsupportedTransactionType),
            (["type": "0x3", "gasPrice": "0x1", "maxFeePerGas": "0x1"], .invalidParameters),
        ]
        for (fields, expected) in cases {
            var object = fields
            object["to"] = "0x0000000000000000000000000000000000000001"
            body["object"] = object
            raw["body"] = body
            let fixture = try authorityFixture(raw)
            guard case .invalidTransaction(let actual) = await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil) else {
                return XCTFail("Expected a terminal transaction error before persistence")
            }
            XCTAssertEqual(actual, expected)
        }
        let admitted = try accepted(await bridge.enqueue(ingress: template.ingress, profileIdentifier: nil))
        XCTAssertEqual(admitted.admissionKind, .new)
    }

    func testEthereumApprovalsRetainOnlyTheReviewedPayloadAndReplayAfterRestart() async throws {
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: RuntimeTestResources.ethereumApprovalFixture()) as? [[String: Any]])
        for (index, row) in cases.enumerated() {
            guard let expected = row["expected"] as? [String: Any] else { continue }
            let name = try XCTUnwrap(row["name"] as? String)
            let source = try XCTUnwrap(row["source"] as? [String: Any])
            let id = 86_100 + index
            let template = try name == "signTransaction" ? makeTransactionFixture(id: id) : makeFixture(id: id, name: name)
            var raw = template.ingress.canonicalPayload.json
            var body = try XCTUnwrap(raw["body"] as? [String: Any])
            body["object"] = source
            raw["body"] = body
            let initial = try authorityFixture(raw)
            let admitted = try accepted(await bridge.enqueue(ingress: initial.ingress, profileIdentifier: nil))
            XCTAssertEqual(admitted.admissionKind, .new)
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let snapshot) = await bridge.load(handle: admitted.handle),
                  case .ethereum(let restored) = snapshot.request?.body else { return XCTFail("Expected the retained approval") }
            XCTAssertEqual(restored.parameters as NSDictionary?, expected as NSDictionary)
            body["object"] = expected
            raw["body"] = body
            let reduced = try authorityFixture(raw)
            XCTAssertEqual(initial.ingress.fingerprint, reduced.ingress.fingerprint)
            XCTAssertEqual(try bodyData(for: initial.ingress), try bodyData(for: reduced.ingress))
            let replay = try accepted(await bridge.enqueue(ingress: reduced.ingress, profileIdentifier: nil))
            XCTAssertEqual(replay.handle, admitted.handle)
            XCTAssertEqual(replay.admissionKind, .replay)
            var different = expected
            if name == "signTransaction" { different["data"] = "0xff" }
            else { different["rpcUrls"] = ["https://unreviewed.example"] }
            body["object"] = different
            raw["body"] = body
            XCTAssertNotEqual(initial.ingress.fingerprint, try authorityFixture(raw).ingress.fingerprint)
            let rejected = await bridge.reject(handle: admitted.handle)
            XCTAssertEqual(rejected, .persisted)
        }
    }

    func testStoredBodyAndRetryFingerprintUseOnlyMethodParametersAndPreserveJSONTypes() async throws {
        let template = try makeFixture(id: 86)
        var raw = template.ingress.canonicalPayload.json
        let deadline = template.request.admissionDeadlineMilliseconds - 1
        raw["admissionDeadline"] = deadline
        var body = try XCTUnwrap(raw["body"] as? [String: Any])
        var object = try XCTUnwrap(body["object"] as? [String: Any])
        object["message"] = true
        object["extensionData"] = [
            "flag": true,
            "number": 1,
            "fraction": 1.25,
            "largeInteger": 9_007_199_254_740_991,
            "values": [true, 1, NSNull()],
        ] as [String: Any]
        body["object"] = object
        raw["body"] = body
        let fixture = try authorityFixture(raw)
        let admitted = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        bridge = makeBridge(clock: { [clock = clock!] in clock.date })
        guard case .found(let snapshot) = await bridge.load(handle: admitted.handle) else {
            return XCTFail("Expected JSON body after restart")
        }
        let request = try XCTUnwrap(snapshot.request)
        XCTAssertEqual(request.admissionDeadlineMilliseconds, deadline)
        let stored = try firstStoredBody("pending")
        XCTAssertEqual(stored, try bodyData(for: fixture.ingress))
        XCTAssertNil(stored.range(of: Data("extensionData".utf8)))
        let replay = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        XCTAssertEqual(replay.handle, admitted.handle)
        XCTAssertEqual(replay.admissionKind, .replay)

        var extensionData = try XCTUnwrap(object["extensionData"] as? [String: Any])
        extensionData["flag"] = 1
        object["extensionData"] = extensionData
        body["object"] = object
        raw["body"] = body
        let equivalent = try authorityFixture(raw)
        XCTAssertEqual(equivalent.ingress.canonicalPayload.json as NSDictionary, fixture.ingress.canonicalPayload.json as NSDictionary)
        let duplicate = try accepted(await bridge.enqueue(ingress: equivalent.ingress, profileIdentifier: nil))
        XCTAssertEqual(duplicate.handle, admitted.handle)

        object["message"] = 1
        body["object"] = object
        raw["body"] = body
        let changed = try authorityFixture(raw)
        guard case .rejected = await bridge.enqueue(ingress: changed.ingress, profileIdentifier: nil) else {
            return XCTFail("A boolean changed to a number must conflict with the original attempt")
        }
    }

    @MainActor
    func testStoredPayloadPreservesDeferredMalformedBodyErrors() async throws {
        let account = WalletAccountDescriptor(
            walletID: "stored-solana-wallet", coin: .solana,
            normalizedAddress: "11111111111111111111111111111111", derivationPath: "m/44'/501'/0'/0'"
        )
        _ = try await grantAuthority(account, id: 90)
        let template = try makeFixture(id: 87)
        let original = template.ingress.canonicalPayload.json
        for (index, provider) in ["ethereum", "solana"].enumerated() {
            var raw = original
            raw["id"] = 87 + index
            raw["enqueueAttempt"] = attempt(for: 87 + index)
            raw["provider"] = provider
            raw["name"] = provider == "ethereum" ? "ecRecover" : "signAllTransactions"
            raw["body"] = provider == "ethereum"
                ? ["address": "", "object": NSNull()]
                : ["publicKey": account.normalizedAddress, "object": ["params": ["messages": NSNull()]]]
            let fixture = try authorityFixture(raw)
            let admitted = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
            guard case .found(let originalSnapshot) = await bridge.load(handle: admitted.handle),
                  let originalBinding = originalSnapshot.requestBinding,
                  case .immediate(let expected) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: originalBinding, catalog: nil) else {
                return XCTFail("Expected the existing deferred provider error")
            }
            bridge = makeBridge(clock: { [clock = clock!] in clock.date })
            guard case .found(let snapshot) = await bridge.load(handle: admitted.handle),
                  let binding = snapshot.requestBinding,
                  case .immediate(let actual) = prepareRequestSynchronouslyForTesting(requestProcessorForTesting(), binding: binding, catalog: nil) else {
                return XCTFail("Expected the deferred provider error after restart")
            }
            XCTAssertEqual(actual.response(for: binding.request)?.json(messages: .testingEnglish) as NSDictionary?, expected.response(for: originalBinding.request)?.json(messages: .testingEnglish) as NSDictionary?)
        }
    }

    func testStoredPayloadEnvelopeLimitIncludesRequestMetadata() async throws {
        let fixture = try makeFixture(id: 89, message: "")
        _ = try accepted(await bridge.enqueue(ingress: fixture.ingress, profileIdentifier: nil))
        var raw = fixture.ingress.canonicalPayload.json
        var body = try XCTUnwrap(raw["body"] as? [String: Any])
        let bodyOverhead = try bodyData(for: fixture.ingress).count
        body["object"] = ["message": String(repeating: "x", count: ExtensionBridge.maximumPayloadBytes - bodyOverhead)]
        let oversizedBodyData = try XCTUnwrap(ExtensionBridge.payloadData(body, options: [.sortedKeys]))
        XCTAssertEqual(oversizedBodyData.count, ExtensionBridge.maximumPayloadBytes)
        raw["body"] = body
        XCTAssertTrue(WireProtocol.validate(.dappRequest, value: raw))
        XCTAssertGreaterThan(
            try XCTUnwrap(ExtensionBridge.payloadData(raw, options: [.sortedKeys])).count,
            ExtensionBridge.maximumPayloadBytes
        )
        let fingerprint = try XCTUnwrap(ExtensionBridge.correlationFingerprint(raw))
        try mutateFirstStoredRecord { record in
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var pending = try XCTUnwrap(state["pending"] as? [String: Any])
            var request = try XCTUnwrap(pending["request"] as? [String: Any])
            request["bodyData"] = oversizedBodyData
            pending["request"] = request
            state["pending"] = pending
            record["state"] = state
            record["requestFingerprint"] = fingerprint
        }
        try await assertStoredProfileUnavailableAndUnchanged()
    }

    func testStoredPayloadMaterializesSnapshotsAndRecoveryDiscovery() throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let ordinary = try makeFixture(id: 901)
        let manual = try makeManualFixture(
            id: 902,
            enqueueAttempt: attempt(for: 902)
        )
        let ordinaryHandle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: ordinary.ingress,
            profileIdentifier: nil
        )).handle
        let manualHandle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: manual.ingress,
            profileIdentifier: nil
        )).handle

        guard case .available(let snapshots) = store.list(profileIdentifier: nil) else {
            return XCTFail("Expected validated snapshots")
        }
        XCTAssertEqual(snapshots[ordinaryHandle]?.handle.id, ordinary.request.id)
        XCTAssertEqual(snapshots[manualHandle]?.handle.id, manual.request.id)

        guard case .found(let ordinarySnapshot) = store.execution.load(handle: ordinaryHandle) else {
            return XCTFail("Expected ordinary snapshot")
        }
        XCTAssertEqual(ordinarySnapshot.request?.id, ordinary.request.id)

        let page = try recoveryRequests(store.listRecoveryRequests(
            profileIdentifier: nil
        ))
        XCTAssertEqual(Set(page.map(\.handle)), [ordinaryHandle, manualHandle])
        XCTAssertEqual(page.filter(\.manual).map(\.handle), [manualHandle])
        guard case .found(let manualSnapshot) = store.execution.load(handle: manualHandle) else {
            return XCTFail("Expected manual switch snapshot")
        }
        XCTAssertEqual(manualSnapshot.request?.id, manual.request.id)

        let coalescing = try makeManualFixture(
            id: 903,
            enqueueAttempt: attempt(for: 903)
        )
        let admission = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: coalescing.ingress,
            profileIdentifier: nil
        ))
        XCTAssertEqual(admission.handle, manualHandle)
        XCTAssertEqual(admission.admissionKind, .coalesced)
    }

    func testStoredPayloadObservesChangesFromAnotherStore() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let otherStore = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let first = try makeFixture(id: 904)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: first.ingress,
            profileIdentifier: nil
        )).handle
        guard case .found = store.execution.load(handle: handle) else {
            return XCTFail("Expected initial request")
        }
        guard case .found = store.execution.load(handle: handle) else {
            return XCTFail("Expected a fresh read of the same request")
        }

        let second = try makeFixture(id: 905)
        _ = try accepted(otherStore.enqueueWithoutNetworkLookupForTesting(ingress: second.ingress, profileIdentifier: nil))
        let completion = await ExtensionBridge(store: otherStore).completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: first.request)
        )
        XCTAssertEqual(completion, .persisted)
        guard case .found(let completed) = store.execution.load(handle: handle) else {
            return XCTFail("Expected the other store's completion")
        }
        XCTAssertEqual(completed.phase, .responded)
        XCTAssertNil(completed.request)

        let persisted = try Data(contentsOf: defaultProfileURL)
        try Data("corrupt profile".utf8).write(to: defaultProfileURL)
        guard case .unavailable = store.execution.load(handle: handle) else {
            return XCTFail("Expected corruption to be observed on the next operation")
        }
        try persisted.write(to: defaultProfileURL)
        guard case .found = store.execution.load(handle: handle) else {
            return XCTFail("Expected a fresh read after the profile is restored")
        }
        try FileManager.default.removeItem(at: defaultProfileURL)
        guard case .missing = store.execution.load(handle: handle) else {
            return XCTFail("Expected removal to be observed on the next operation")
        }
    }

    func testCachedProfileStillChecksExpectedProfileIdentity() throws {
        let profileIdentifier = UUID()
        let profile = ExtensionRequestProfile.State(
            profileIdentifier: profileIdentifier, authorityEpoch: UUID(),
            revocationCursor: .init(epoch: UUID(), sequence: 0)
        )
        let data = try ExtensionRequestProfileCodec.encode(profile)
        var codec = ExtensionRequestProfileCodec()
        for expectedIdentifier in [profileIdentifier, profileIdentifier, nil, UUID(), profileIdentifier] {
            let decoded = codec.decodeProfile(
                data, expectedIdentifier: expectedIdentifier, recoverAuthority: true
            )
            XCTAssertEqual(decoded != nil, expectedIdentifier == profileIdentifier)
        }
    }

    func testProfileCacheSchedulesOneEvictionEvenWhenInvalidated() throws {
        let state = ExtensionRequestProfile.State(profileIdentifier: nil, authorityEpoch: UUID(),
                                                 revocationCursor: .init(epoch: UUID(), sequence: 0))
        let data = try ExtensionRequestProfileCodec.encode(state)
        var codec = ExtensionRequestProfileCodec()
        var scheduled = 0
        for _ in 0..<2 {
            XCTAssertNotNil(codec.decodeProfile(data, expectedIdentifier: nil, recoverAuthority: true))
            codec.scheduleEvictionIfNeeded { scheduled += 1 }
            codec.invalidate()
        }
        XCTAssertEqual(scheduled, 1)
        codec.evict()
        codec.scheduleEvictionIfNeeded { scheduled += 1 }
        XCTAssertEqual(scheduled, 1)
        XCTAssertNotNil(codec.decodeProfile(data, expectedIdentifier: nil, recoverAuthority: true))
        codec.scheduleEvictionIfNeeded { scheduled += 1 }
        XCTAssertEqual(scheduled, 2)
    }

    @MainActor
    func testCachedProfileStillExpiresRequestsAndRecoversReleasedBroadcasts() async throws {
        let pending = try makeFixture(id: 906)
        let pendingHandle = try accepted(await bridge.enqueue(ingress: pending.ingress, profileIdentifier: nil)).handle
        let execution = try await makeExecutableNativePermit(id: 907)
        let checkpoint = await prepareReviewedBroadcast(execution.permit)
        XCTAssertEqual(checkpoint, .persisted)
        let warmStatus = await bridge.responseStatus(
            handle: execution.handle, configurationKey: execution.request.configurationKey, access: .worker
        )
        XCTAssertEqual(warmStatus, .pending)
        let original = try Data(contentsOf: defaultProfileURL)

        clock.setDate(pending.request.admissionDeadline.addingTimeInterval(1))
        execution.permit.releaseLease()
        XCTAssertEqual(try Data(contentsOf: defaultProfileURL), original)
        await bridge.performMaintenance(profileIdentifier: nil)

        let expired = try await deliveredAuthority(pendingHandle)
        XCTAssertEqual((expired.response["error"] as? [String: Any])?["code"] as? Int, 4001)
        let recovered = try await deliveredAuthority(execution.handle)
        XCTAssertTrue(NSDictionary(dictionary: recovered.response).isEqual(to: execution.permit.recoveryResponse.json(messages: .testingEnglish)))
    }

    @MainActor
    func testCanonicalBodySurvivesClaimReleaseRollbackAndBroadcast() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        let fixture = try makeTransactionFixture(id: 906)
        let rawObject = fixture.ingress.canonicalPayload.json
        let originalData = try JSONSerialization.data(
            withJSONObject: rawObject,
            options: [.prettyPrinted, .sortedKeys]
        )
        XCTAssertNotEqual(originalData, try XCTUnwrap(ExtensionBridge.payloadData(fixture.ingress.canonicalPayload.json, options: [.sortedKeys])))
        let ingress = ExtensionBridge.Ingress(
            request: fixture.request,
            canonicalPayload: try XCTUnwrap(WireProtocol.JSONObject(JSONSerialization.jsonObject(with: originalData))),
            fingerprint: fixture.ingress.fingerprint,
            authority: fixture.ingress.authority,
            replayOnly: false,
            responseOwner: fixture.ingress.responseOwner,
            approvalWindow: fixture.ingress.approvalWindow
        )
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(ingress: ingress, profileIdentifier: nil)).handle
        let initialClaim = try approvalClaim(store.execution.claim(handle: handle))
        XCTAssertEqual(try firstStoredBody("claimed"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(store.execution.abandon(claim: initialClaim), .persisted)
        XCTAssertEqual(try firstStoredBody("pending"), try bodyData(for: fixture.ingress))

        let rollbackClaim = try approvalClaim(store.execution.claim(handle: handle))
        XCTAssertTrue(rollbackClaim.adoptForExecution())
        XCTAssertEqual(store.execution.abandon(claim: rollbackClaim), .persisted)
        XCTAssertEqual(try firstStoredBody("pending"), try bodyData(for: fixture.ingress))

        let claim = try approvalClaim(store.execution.claim(handle: handle))
        let permit = try await reviewedExecution(claim)
        _ = permit.recoveryResponse
        XCTAssertEqual(prepareReviewedBroadcast(permit, in: store), .persisted)
        XCTAssertEqual(try firstStoredBody("broadcastPrepared"), try bodyData(for: fixture.ingress))
        XCTAssertEqual(completeReviewedExecution(permit, in: store), .persisted)
        guard case .found(let completed) = store.execution.load(handle: handle) else {
            return XCTFail("Expected completed snapshot")
        }
        XCTAssertNil(completed.request)
    }

    @MainActor
    func testStoredPayloadSupportsExpiryAndAbandonedExecutionRecovery() async throws {
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date }
        ))
        for (index, state) in ["pending", "claimed", "broadcastPrepared"].enumerated() {
            let fixture = try makeTransactionFixture(id: 907 + index)
            let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
                ingress: fixture.ingress,
                profileIdentifier: nil
            )).handle
            var expectedRecovery: ResponseToExtension?
            if state != "pending" {
                let claim = try approvalClaim(store.execution.claim(handle: handle))
                if state == "broadcastPrepared" {
                    let permit = try await reviewedExecution(claim)
                    expectedRecovery = permit.recoveryResponse
                    XCTAssertEqual(prepareReviewedBroadcast(permit, in: store), .persisted)
                    permit.releaseLease()
                } else {
                    claim.releaseUnapproved()
                }
            }
            clock.setDate(clock.date.addingTimeInterval(ExtensionBridge.requestTTL))
            guard case .found(let recovered) = store.execution.load(handle: handle) else {
                return XCTFail("Expected recovery from \(state)")
            }
            XCTAssertEqual(recovered.phase, .responded)
            XCTAssertNil(recovered.request)
            let terminal = try responseJSON(store.delivery.prepareResponseDelivery(
                handle: handle, configurationKey: fixture.request.configurationKey, document: testDocumentIdentity
            ))
            let expected = expectedRecovery ?? ResponseToExtension(for: fixture.request, payload: .error(.userRejected))
            XCTAssertEqual(terminal as NSDictionary, expected.json(messages: .testingEnglish) as NSDictionary)
        }
    }

    func testStoredPayloadSurvivesFailedAndAmbiguousWrites() async throws {
        let failBeforeWrite = LockedTestValue(false)
        let failAfterWrite = LockedTestValue(false)
        let store = ExtensionRequestFileStore(rootURL: rootURL, directoryBoundary: rootURL, dependencies: storeDependenciesForTesting(
            clock: { [clock = clock!] in clock.date },
            fileIO: approvalStoreIO(directoryBoundary: rootURL) { io in
                let baseIO = io
                io.replace = { data, url in
                if failBeforeWrite.value { throw Failure.injectedWrite }
                try baseIO.replace(data, url)
                if failAfterWrite.value { throw Failure.injectedWrite }
            }
            }
        ))
        let fixture = try makeFixture(id: 910)
        let handle = try accepted(store.enqueueWithoutNetworkLookupForTesting(
            ingress: fixture.ingress,
            profileIdentifier: nil
        )).handle
        failBeforeWrite.value = true
        XCTAssertEqual(store.execution.reject(handle: handle), .retryablePersistenceFailure)
        failBeforeWrite.value = false
        guard case .found(let pending) = store.execution.load(handle: handle) else {
            return XCTFail("Expected the persisted pending request after a failed write")
        }
        XCTAssertEqual(pending.phase, .queued)
        XCTAssertEqual(pending.request?.id, fixture.request.id)

        failAfterWrite.value = true
        let completion = await ExtensionBridge(store: store).completeImmediate(
            handle: handle,
            resolution: immediateResolution(for: fixture.request)
        )
        XCTAssertEqual(completion, .persisted)
        failAfterWrite.value = false
        guard case .found(let completed) = store.execution.load(handle: handle) else {
            return XCTFail("Expected completion after exact read-back recovery")
        }
        XCTAssertNil(completed.request)
    }

    func testNativeTransactionDecisionRebuildsOnlyMutableExecutionFields() async throws {
        let original = TransactionDraft(
            from: "0x0000000000000000000000000000000000000001",
            to: "0x0000000000000000000000000000000000000002",
            nonce: "0x1",
            gas: "0xc350",
            value: "0x3",
            data: "0x1234",
            preparedFee: .legacy(gasPrice: 10),
            feeSource: .manual
        )
        var edited = original
        edited.nonce = "0x" + String(repeating: "0", count: 64) + "2"
        edited.gas = "0x" + String(repeating: "0", count: 64) + "6000"
        edited.replacePreparedFee(
            .legacy(gasPrice: 20),
            provenance: .init(gasPrice: .slider)
        )
        let resolvedNetwork = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(
                    URL(string: "https://rpc.example")!
                ),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let account = WalletAccount(
            address: original.from,
            coin: .ethereum,
            derivation: .default,
            derivationPath: "m/44'/60'/0'/0/0",
            publicKey: "",
            extendedPublicKey: ""
        )
        let action = SendTransactionAction(
            transaction: original,
            resolvedNetwork: resolvedNetwork,
            walletId: "wallet",
            account: account
        )
        let execution = try XCTUnwrap(
            preflightedTransactionForTesting(
                edited,
                reviewedNetwork: resolvedNetwork,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            )
        )
        let rebuilt = try XCTUnwrap(execution.resolved(for: action)).transaction
        XCTAssertEqual(rebuilt.from, original.from)
        XCTAssertEqual(rebuilt.to, original.to)
        XCTAssertEqual(rebuilt.value, original.value)
        XCTAssertEqual(rebuilt.data, original.data)
        XCTAssertEqual(rebuilt.accessList, original.accessList)
        XCTAssertEqual(rebuilt.nonce, "0x2")
        XCTAssertEqual(rebuilt.gas, "0x6000")
        XCTAssertEqual(rebuilt.preparedFee, edited.preparedFee)
        XCTAssertEqual(rebuilt.feeProvenance, edited.feeProvenance)

        let changedEndpoint = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(
                    URL(string: "https://other-rpc.example")!
                ),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let changedAction = SendTransactionAction(
            transaction: original,
            resolvedNetwork: changedEndpoint,
            walletId: "wallet",
            account: account
        )
        XCTAssertNil(execution.resolved(for: changedAction))

    }

    func testTransactionDecisionPreservesFeeProvenance() throws {
        let network = ResolvedEthereumNetwork(
            network: EthereumNetwork(
                chainId: 1,
                name: "Ethereum",
                symbol: "ETH",
                nativeCurrencyDecimals: 18,
                rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
                isTestnet: false,
                mightShowPrice: true,
                explorer: nil
            ),
            source: .custom
        )
        let legacy = PreparedTransactionFee.legacy(gasPrice: 10)
        let eip1559 = PreparedTransactionFee.eip1559(
            maxPriorityFeePerGas: 2,
            maxFeePerGas: 10
        )
        let sources: [TransactionFeeSource] = [.automatic, .dapp, .slider, .manual]
        var cases: [(PreparedTransactionFee, TransactionFeeProvenance)] = [
            (legacy, .init()),
            (eip1559, .init()),
            (eip1559, .init(maxPriorityFeePerGas: .dapp, maxFeePerGas: .manual)),
        ]
        for source in sources {
            cases.append((legacy, .init(gasPrice: source)))
            cases.append((eip1559, .init(maxPriorityFeePerGas: source, maxFeePerGas: source)))
        }

        for (fee, provenance) in cases {
            let transaction = TransactionDraft(
                from: "0x0000000000000000000000000000000000000001",
                to: "0x0000000000000000000000000000000000000002",
                nonce: "0x1",
                gas: "0x5208",
                value: "0x0",
                data: "0x",
                preparedFee: fee,
                feeProvenance: provenance
            )
            let action = SendTransactionAction(
                transaction: transaction,
                resolvedNetwork: network,
                walletId: "wallet",
                account: WalletAccount(
                    address: transaction.from,
                    coin: .ethereum,
                    derivation: .default,
                    derivationPath: "m/44'/60'/0'/0/0",
                    publicKey: "",
                    extendedPublicKey: ""
                )
            )
            let execution = try XCTUnwrap(preflightedTransactionForTesting(
                transaction,
                reviewedNetwork: network,
                approvedAccount: WalletAccountDescriptor(walletID: action.walletId, account: action.account)
            ))
            let rebuilt = try XCTUnwrap(execution.resolved(for: action)).transaction
            XCTAssertEqual(rebuilt.preparedFee, fee)
            XCTAssertEqual(rebuilt.feeProvenance, provenance)
        }
    }

    private func firstStoredBody(_ state: String) throws -> Data {
        let request = try XCTUnwrap(firstStoredState(state)["request"] as? [String: Any])
        return try XCTUnwrap(request["bodyData"] as? Data)
    }
}

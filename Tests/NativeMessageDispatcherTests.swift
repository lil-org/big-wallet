import WalletDomain
import Foundation
import XCTest
@testable import Big_Wallet
@testable import WalletAuthority
@testable import WalletFlows
@testable import WalletNetworking

@MainActor
final class NativeMessageDispatcherTests: XCTestCase {
    func testAdmittedIngressCannotChangeProfileOrEscapePrivateBrowsing() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            let message = try await fixture.connectionMessage(profile: profile)
            let wire = try XCTUnwrap(WireProtocol.object(.dappRequest, value: message))
            func admitted(privateBrowsing: Bool) throws -> ExtensionBridge.Ingress {
                var transport = message
                transport[WireProtocol.nativeContextKey] = [
                    "source": "site", "privateBrowsing": privateBrowsing,
                    "site": ["host": "wallet.example", "configurationKey": fixture.origin],
                    "document": ["tabId": 1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"],
                ]
                let context = try XCTUnwrap(NativeRequestContext.extract(from: transport, profileIdentifier: profile)).context
                guard case .accepted(let ingress) = ExtensionBridge.admittedIngress(wire: wire, context: context) else {
                    throw CocoaError(.coderInvalidValue)
                }
                return ingress
            }
            guard case .rejected = await fixture.bridge.enqueue(ingress: try admitted(privateBrowsing: false), profileIdentifier: nil) else {
                return XCTFail("Transport-bound ingress must retain its Safari profile")
            }
            guard case .rejected = await fixture.bridge.enqueue(ingress: try admitted(privateBrowsing: true), profileIdentifier: profile) else {
                return XCTFail("Transport-bound ingress cannot become a nonprivate request")
            }
            guard case .accepted = await fixture.bridge.enqueue(ingress: try admitted(privateBrowsing: false), profileIdentifier: profile) else {
                return XCTFail("The original nonprivate transport context must remain admissible")
            }
        }
    }

    func testTypedDappAdmissionPreservesCanonicalReplayIdentity() async throws {
        try await withFixture { fixture in
            let message = try await fixture.connectionMessage()
            let deadline = try XCTUnwrap(message["admissionDeadline"] as? Int)
            let expectedCanonical = try canonical(message.filter { $0.key != "approvalWindow" })
            let attempts: [(Bool?, Int)] = [(nil, 60_000), (false, 1_000), (true, 0)]
            var fingerprint: Data?
            for (replayOnly, remaining) in attempts {
                var transport = message
                let cutoff = deadline - 60_000 + remaining
                transport["approvalWindow"] = ["deadline": cutoff, "remaining": remaining]
                transport["replayOnly"] = replayOnly
                transport[WireProtocol.nativeContextKey] = [
                    "source": "site", "privateBrowsing": false,
                    "site": ["host": "wallet.example", "configurationKey": fixture.origin],
                    "document": ["tabId": 1, "frameId": 0, "documentSession": String(repeating: "a", count: 32)],
                ]
                let admission = try fixture.ingressGate.admit(transport, profileIdentifier: nil)
                defer { admission.finish() }
                guard case .dapp(let ingress) = admission.request else { return XCTFail("Expected a dapp admission") }
                XCTAssertEqual(try canonical(ingress.canonicalPayload.json), expectedCanonical)
                XCTAssertEqual(ingress.request.admissionDeadlineMilliseconds, deadline)
                XCTAssertEqual(ingress.approvalWindow?.deadline, Date(timeIntervalSince1970: TimeInterval(cutoff) / 1_000))
                XCTAssertEqual(ingress.replayOnly, replayOnly ?? false)
                if let fingerprint { XCTAssertEqual(ingress.fingerprint, fingerprint) }
                else { fingerprint = ingress.fingerprint }
            }
        }
    }

    func testEncodedDappPayloadRejectionPreservesCorrelationBeforeDispatch() async throws {
        try await withFixture { fixture in
            var message = try await fixture.connectionMessage()
            message["body"] = ["address": "", "chainId": "0x1", "object": [
                "note": String(repeating: "\u{01}", count: 50_000),
            ]]
            let response = try await fixture.dispatch(message)
            XCTAssertEqual(response["id"] as? Int, 1)
            XCTAssertEqual(response["nativeAdmissionRejected"] as? Bool, true)
            XCTAssertEqual(response["reason"] as? String, "request_too_large")
            XCTAssertEqual(response["code"] as? Int, -32_005)
            XCTAssertEqual(response["dispatched"] as? Bool, false)
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    func testRecoveryIsDirectAndBoundToTheCurrentProfileAcrossBothApprovalPolicies() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            var message = try await fixture.connectionMessage(profile: profile)
            message["name"] = "ecRecover"
            message["body"] = ["address": "", "object": [
                "message": "0x466f6f",
                "signature": "0x21a779d499957e7fd39392d49a079679009e60e492d9654a148829be43d2490736ec72bc4a5644047d979c3cf4ebe2c1c514044cf436b063cb89fc6676be71101b",
            ]]
            for policy in [NativeMessageDispatcher.ApprovalPolicy.native, .popup] {
                let reply = try await fixture.dispatch(message, policy: policy, profile: profile)
                XCTAssertEqual(Set(reply.keys), ["id", "state", "response"])
                let response = try XCTUnwrap(reply["response"] as? [String: Any])
                XCTAssertEqual(response["id"] as? Int, 1)
                XCTAssertEqual(response["name"] as? String, "ecRecover")
                XCTAssertEqual((response["result"] as? String)?.lowercased(), "0xd0972e2312518ca15a2304d56ff9cc0b7ea0ea37")
                XCTAssertEqual(response["approvalCommitted"] as? Bool, false)
                let state = try XCTUnwrap(reply["state"] as? [String: Any])
                XCTAssertEqual(state["context"] as? String, (message["authority"] as? [String: Any])?["context"] as? String)
                XCTAssertNil(state["ethereumNonceEpoch"])
            }
            let changed = try await fixture.dispatch(message, profile: UUID())
            let refused = try XCTUnwrap(changed["response"] as? [String: Any])
            XCTAssertEqual((refused["error"] as? [String: Any])?["code"] as? Int, 4100)
            var malformed = message
            malformed["body"] = ["address": "", "object": ["message": "0xff", "signature": "0x00"]]
            let failed = try await fixture.dispatch(malformed, profile: profile)
            let response = try XCTUnwrap(failed["response"] as? [String: Any])
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32_603)
            let blocked = try await fixture.dispatch(message, privateBrowsing: true, profile: profile)
            XCTAssertEqual((blocked["error"] as? [String: Any])?["code"] as? Int, 4200)
            await assertFailure(.invalidMessage) { try await fixture.dispatch(message, source: "worker") }
            await assertFailure(.invalidMessage) { try await fixture.dispatch(message, siteOrigin: "https://other.example") }
            var expired = message
            expired["approvalWindow"] = ["deadline": try XCTUnwrap(message["admissionDeadline"] as? Int), "remaining": 0]
            let timeout = try await fixture.dispatch(expired, profile: profile)
            XCTAssertEqual((timeout["error"] as? [String: Any])?["code"] as? Int, 4001)
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertEqual(fixture.bridgeCalls.value, Array(repeating: "configuration", count: 4))
            guard case .available(let pending) = await fixture.bridge.list(profileIdentifier: profile) else {
                return XCTFail("Expected an empty approval queue")
            }
            XCTAssertTrue(pending.isEmpty)
        }
    }

    func testUnauthorizedTransactionPrecedesUnsupportedInstructionsAndConflictingData() async throws {
        try await withFixture { fixture in
            var message = try await fixture.connectionMessage()
            message["name"] = "signTransaction"
            let cases: [[String: Any]] = [
                ["authorizationList": []],
                ["blobVersionedHashes": ["0x01"]],
                ["input": "0x01", "data": "0x02"],
            ]
            for object in cases {
                message["body"] = ["address": "", "chainId": "0x1", "object": object]
                let response = try await fixture.dispatch(message)
                let envelope = try XCTUnwrap(response["reply"] as? [String: Any])
                let terminal = try XCTUnwrap(envelope["response"] as? [String: Any])
                XCTAssertEqual((terminal["error"] as? [String: Any])?["code"] as? Int, 4100)
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertEqual(fixture.bridgeCalls.value, Array(repeating: "enqueue", count: cases.count))
        }
    }

    func testMalformedCommandsNeverReachDependencies() async throws {
        try await withFixture { fixture in
            for message: [String: Any] in [
                ["id": 1, "subject": "executeNativeApproval", "workflowVersion": ExtensionBridge.workflowVersion],
                ["id": 1, "subject": "openApp", "workflowVersion": ExtensionBridge.workflowVersion + 1],
                ["id": 1, "subject": "openApp", "workflowVersion": ExtensionBridge.workflowVersion, "unexpected": true],
            ] {
                await assertFailure(.invalidMessage) { try await fixture.dispatch(message) }
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testPlatformPolicyAndPrivateBrowsingPreserveRouting() async throws {
        try await withFixture { fixture in
            let open = fixture.command("openApp")
            let opened = try await fixture.dispatch(open, source: "worker", privateBrowsing: true)
            XCTAssertEqual(opened["opened"] as? Bool, true)
            await assertFailure(.unsupportedOperation) { try await fixture.dispatch(open, policy: .popup, source: "worker") }
            let popup = fixture.command("getPendingRequests")
            await assertFailure(.unsupportedOperation) { try await fixture.dispatch(popup, source: "popup") }
            _ = try await fixture.dispatch(popup, policy: .popup, source: "popup")
            _ = try await fixture.dispatch(popup, policy: .popup, source: "popup", privateBrowsing: true)
            XCTAssertEqual(fixture.calls.value, ["open", "popup", "privatePopup"])
            for message in [fixture.command("getRecoveryRequests"), fixture.command("maintainProfile"), fixture.command("getLatestConfiguration", fields: [
                "configurationKey": fixture.origin,
            ])] {
                await assertFailure(.unsupportedOperation) { try await fixture.dispatch(message, source: "worker", privateBrowsing: true) }
            }
            XCTAssertEqual(fixture.calls.value, ["open", "popup", "privatePopup"])
        }
    }

    func testNativeAdmissionAndReplayKeepStoredIdentity() async throws {
        try await withFixture { fixture in
            let message = try await fixture.connectionMessage()
            let first = try await fixture.dispatch(message)
            var retry = message
            let deadline = try XCTUnwrap(message["admissionDeadline"] as? Int)
            retry["approvalWindow"] = ["deadline": deadline - 30_000, "remaining": 30_000]
            let replay = try await fixture.dispatch(retry)
            XCTAssertEqual(first["admissionKind"] as? String, "new")
            XCTAssertEqual(replay["admissionKind"] as? String, "replay")
            XCTAssertEqual(first["requestToken"] as? String, replay["requestToken"] as? String)
            XCTAssertEqual(first["approvalRequired"] as? Bool, true)
            XCTAssertEqual(fixture.calls.value, ["materialize", "reconcile", "materialize", "reconcile"])
            guard case .available(let requests, _) = await fixture.bridge.listRecoveryRequests(profileIdentifier: nil) else {
                return XCTFail("Expected stored request")
            }
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testUnavailableSameChainAdmissionRetriesWithoutMaterializingOrReconciling() async throws {
        let network = ResolvedEthereumNetwork(network: EthereumNetwork(
            chainId: 1, name: "Custom", symbol: "ETH", nativeCurrencyDecimals: 18,
            rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
            isTestnet: true, mightShowPrice: false, explorer: nil
        ), source: .custom)
        for policy in [NativeMessageDispatcher.ApprovalPolicy.native, .popup] {
            let available = LockedTestValue(false)
            let lookups = LockedTestValue(0)
            try await withFixture(ethereumNetworkResolver: { chainId in
                lookups.withValue { $0 += 1 }
                XCTAssertEqual(chainId, network.network.chainId)
                return available.value ? .resolved(network) : .unavailable
            }) { fixture in
                var message = try await fixture.connectionMessage()
                message["name"] = "switchEthereumChain"
                message["body"] = ["address": "", "chainId": "0x1", "object": ["chainId": "0x1"]]

                await assertFailure(.bridgeUnavailable) { try await fixture.dispatch(message, policy: policy) }

                XCTAssertEqual(lookups.value, 1)
                XCTAssertTrue(fixture.calls.value.isEmpty)
                XCTAssertEqual(fixture.bridgeCalls.value, ["enqueue"])
                guard case .available(let requests) = await fixture.bridge.list(profileIdentifier: nil) else {
                    return XCTFail("Expected readable admission storage")
                }
                XCTAssertTrue(requests.isEmpty)

                available.value = true
                let retried = try await fixture.dispatch(message, policy: policy)
                XCTAssertEqual(retried["admissionKind"] as? String, "new")
                XCTAssertEqual(retried["approvalRequired"] as? Bool, false)
                XCTAssertEqual(lookups.value, 2)
                XCTAssertTrue(fixture.calls.value.isEmpty)
                let replay = try await fixture.dispatch(message, policy: policy)
                XCTAssertEqual(replay["admissionKind"] as? String, "replay")
                XCTAssertEqual(replay["requestToken"] as? String, retried["requestToken"] as? String)
                XCTAssertEqual(replay["approvalRequired"] as? Bool, false)
                XCTAssertEqual(lookups.value, 2)
                XCTAssertTrue(fixture.calls.value.isEmpty)

                let response = try await fixture.dispatch(fixture.command("pollResponse", fields: [
                    "configurationKey": fixture.origin, "requestToken": try XCTUnwrap(retried["requestToken"]),
                    "maintenance": "none",
                ]), policy: policy)
                let terminal = try XCTUnwrap(response["response"] as? [String: Any])
                XCTAssertTrue(terminal["result"] is NSNull)
            }
        }
    }

    func testUnavailableBundledChainSwitchesPersistTerminalErrorsWithoutOpeningApproval() async throws {
        let resolver = NetworkResolver(catalog: nil, catalogOwnedChainIds: [1, 10], customSnapshot: {
            XCTFail("Unavailable bundled routes must not read custom networks")
            return .empty
        }, freshCustomSnapshot: {
            XCTFail("Unavailable bundled routes must not refresh custom networks")
            return .unavailable
        })
        for policy in [NativeMessageDispatcher.ApprovalPolicy.native, .popup] {
            for targetChain in ["0x1", "0xa"] {
                try await withFixture(ethereumNetworkResolver: resolver.approvalResolution,
                    resolveImmediate: { $0.response(for: $1, networkResolver: resolver.resolution) }) { fixture in
                    fixture.admission = DappRequestAdmission(store: fixture.bridge,
                        requestProcessor: requestProcessorForTesting(ethereumNetworkResolver: resolver.approvalResolution),
                        reviewCatalog: {
                            XCTFail("An unavailable bundled route must fail without reading wallets")
                            return nil
                        })
                    var message = try await fixture.connectionMessage()
                    message["name"] = "switchEthereumChain"
                    message["body"] = ["address": "", "chainId": "0x1", "object": ["chainId": targetChain]]

                    let admitted = try await fixture.dispatch(message, policy: policy)
                    XCTAssertEqual(admitted["admissionKind"] as? String, "new")
                    XCTAssertEqual(admitted["approvalRequired"] as? Bool, false)
                    let token = try XCTUnwrap(RequestToken(rawValue: admitted["requestToken"] as? String ?? ""))
                    let handle = RequestHandle(id: 1, token: token, profileIdentifier: nil)
                    guard case .found(let stored) = await fixture.bridge.load(handle: handle) else {
                        return XCTFail("The terminal failure must be stored for delivery")
                    }
                    XCTAssertEqual(stored.phase, .responded)
                    let expectedCalls = targetChain == "0x1" ? [] : ["materialize"]
                    XCTAssertEqual(fixture.calls.value, expectedCalls)

                    let poll = fixture.command("pollResponse", fields: [
                        "configurationKey": fixture.origin, "requestToken": token.rawValue, "maintenance": "none",
                    ])
                    let delivery = try await fixture.dispatch(poll, policy: policy)
                    let terminal = try XCTUnwrap(delivery["response"] as? [String: Any])
                    let error = try XCTUnwrap(terminal["error"] as? [String: Any])
                    XCTAssertEqual(error["code"] as? Int, -32_603)
                    XCTAssertNil(terminal["result"])
                    let state = try XCTUnwrap(delivery["state"] as? [String: Any])
                    let ethereum = try XCTUnwrap(state["ethereum"] as? [String: String])
                    XCTAssertEqual(ethereum["chainId"], "0x1")

                    let replay = try await fixture.dispatch(message, policy: policy)
                    XCTAssertEqual(replay["admissionKind"] as? String, "replay")
                    XCTAssertEqual(replay["requestToken"] as? String, token.rawValue)
                    XCTAssertEqual(replay["approvalRequired"] as? Bool, false)
                    let redelivery = try await fixture.dispatch(poll, policy: policy)
                    XCTAssertEqual(try canonical(redelivery["response"]), try canonical(terminal))
                    XCTAssertEqual(fixture.calls.value, expectedCalls)
                }
            }
        }
    }

    func testContendedCustomNetworkPreparationRetriesAdmissionWithoutOpeningApproval() async throws {
        for policy in [NativeMessageDispatcher.ApprovalPolicy.native, .popup] {
            let networks = CustomNetworkSnapshot(records: ["0x1", "0xa"].map { chainId in
                EthereumNetworkFromDapp(
                    chainId: chainId, rpcUrls: ["https://rpc.example"], blockExplorerUrls: [],
                    nativeCurrency: .init(decimals: 18, name: "Custom Coin", symbol: "CUS"), chainName: "Custom"
                )
            })
            let reads = LockedTestValue(0)
            let entered = expectation(description: "Same-chain admission is refreshing custom networks")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let cache = CustomNetworkCache(loader: {
                if reads.increment() == 2 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
                return .loaded(networks)
            })
            XCTAssertEqual(cache.snapshot().entriesByChainId.count, 2)
            let resolver = NetworkResolver(
                catalog: try NetworkCatalog(records: []), catalogOwnedChainIds: [],
                customSnapshot: { cache.snapshot() }, freshCustomSnapshot: { cache.refreshSnapshot() }
            )
            try await withFixture(ethereumNetworkResolver: resolver.approvalResolution,
                resolveImmediate: { $0.response(for: $1, networkResolver: resolver.resolution) }) { fixture in
                fixture.admission = DappRequestAdmission(store: fixture.bridge,
                    requestProcessor: requestProcessorForTesting(ethereumNetworkResolver: resolver.approvalResolution),
                    reviewCatalog: {
                        XCTFail("A disconnected chain switch must not read wallets")
                        return nil
                    })
                let otherOrigin = "https://other.example"
                var otherMessage = try await fixture.connectionMessage(origin: otherOrigin)
                otherMessage["id"] = 2
                otherMessage["name"] = "switchEthereumChain"
                otherMessage["body"] = ["address": "", "chainId": "0x1", "object": ["chainId": "0x1"]]
                let otherDocument = NativeRequestContext.DocumentIdentity(tabID: 2, frameID: 0,
                    documentID: nil, documentSession: String(repeating: "b", count: 32))
                let refreshing = Task {
                    let response = try await fixture.dispatch(otherMessage, policy: policy,
                        siteOrigin: otherOrigin, document: otherDocument)
                    return try XCTUnwrap(WireProtocol.JSONObject(response))
                }
                await fulfillment(of: [entered], timeout: 2)

                var message = try await fixture.connectionMessage()
                message["name"] = "switchEthereumChain"
                message["body"] = ["address": "", "chainId": "0x1", "object": ["chainId": "0xa"]]
                await assertFailure(.bridgeUnavailable) { try await fixture.dispatch(message, policy: policy) }

                XCTAssertEqual(reads.value, 2)
                XCTAssertEqual(fixture.calls.value, ["materialize"])
                guard case .available(let requests) = await fixture.bridge.list(profileIdentifier: nil) else {
                    return XCTFail("Expected the retryable request to remain stored")
                }
                let pending = try XCTUnwrap(requests.values.first)
                XCTAssertEqual(requests.count, 1)
                XCTAssertEqual(pending.phase, .queued)
                XCTAssertEqual(pending.configurationKey, fixture.origin)

                release.signal()
                let otherAdmission = try await refreshing.value
                XCTAssertEqual(otherAdmission["approvalRequired"] as? Bool, false)
                let replay = try await fixture.dispatch(message, policy: policy)
                XCTAssertEqual(replay["admissionKind"] as? String, "replay")
                XCTAssertEqual(replay["requestToken"] as? String, pending.handle.requestToken)
                XCTAssertEqual(replay["approvalRequired"] as? Bool, false)
                XCTAssertEqual(reads.value, 3)
                XCTAssertEqual(fixture.calls.value, ["materialize", "materialize"])

                let delivery = try await fixture.dispatch(fixture.command("pollResponse", fields: [
                    "configurationKey": fixture.origin, "requestToken": pending.handle.requestToken,
                    "maintenance": "none",
                ]), policy: policy)
                let terminal = try XCTUnwrap(delivery["response"] as? [String: Any])
                XCTAssertTrue(terminal["result"] is NSNull)
                XCTAssertNil(terminal["error"])
                let state = try XCTUnwrap(delivery["state"] as? [String: Any])
                let ethereum = try XCTUnwrap(state["ethereum"] as? [String: String])
                XCTAssertEqual(ethereum["chainId"], "0xa")
                XCTAssertEqual(ethereum["address"], "")
            }
        }
    }

    func testDocumentOwnershipRejectsForeignReplayFocusPollAndAcknowledgement() async throws {
        try await withFixture { fixture in
            let original = NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                documentID: "original-document", documentSession: String(repeating: "a", count: 32))
            let message = try await fixture.connectionMessage()
            let admitted = try await fixture.dispatch(message, document: original)
            let token = try XCTUnwrap(RequestToken(rawValue: admitted["requestToken"] as? String ?? ""))
            let handle = RequestHandle(id: 1, token: token, profileIdentifier: nil)
            let identity: [String: Any] = ["configurationKey": fixture.origin, "requestToken": token.rawValue]
            for foreign in [
                NativeRequestContext.DocumentIdentity(tabID: 2, frameID: 0,
                    documentID: original.documentID, documentSession: original.documentSession),
                NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                    documentID: "replacement-document", documentSession: original.documentSession),
                NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                    documentID: original.documentID, documentSession: String(repeating: "b", count: 32)),
                NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                    documentID: nil, documentSession: original.documentSession),
            ] {
                fixture.calls.value = []
                let replay = try await fixture.dispatch(message, document: foreign)
                XCTAssertNil(replay["requestToken"])
                await assertFailure(.invalidMessage) {
                    try await fixture.dispatch(fixture.command("showApproval", fields: identity), document: foreign)
                }
                XCTAssertTrue(fixture.calls.value.isEmpty)
                let poll = try await fixture.dispatch(fixture.command("pollResponse", fields:
                    identity.merging(["maintenance": "interactive"]) { _, new in new }), document: foreign)
                XCTAssertEqual(poll["missing"] as? Bool, true)
                let acknowledgement = try await fixture.dispatch(fixture.command("acknowledgeResponse", fields: identity), document: foreign)
                XCTAssertEqual(acknowledgement["missing"] as? Bool, true)
            }
            let rejected = await fixture.bridge.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
            let poll = fixture.command("pollResponse", fields: identity.merging(["maintenance": "none"]) { _, new in new })
            let delivered = try await fixture.dispatch(poll, document: original)
            XCTAssertNotNil(delivered["response"])
            let acknowledgement = try await fixture.dispatch(fixture.command("acknowledgeResponse", fields: identity), document: original)
            XCTAssertEqual(acknowledgement["acknowledged"] as? Bool, true)
        }
    }

    func testManualSwitchCoalescingKeepsDocumentAndWorkerOwnersSeparate() async throws {
        try await withFixture { fixture in
            let firstDocument = NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                documentID: nil, documentSession: String(repeating: "a", count: 32))
            let secondDocument = NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0,
                documentID: nil, documentSession: String(repeating: "b", count: 32))
            func manualMessage() async throws -> [String: Any] {
                var message = try await fixture.connectionMessage()
                message.removeValue(forKey: "approvalWindow")
                message["provider"] = "unknown"
                message["name"] = "switchAccount"
                message["body"] = [String: Any]()
                return message
            }
            let first = try await fixture.dispatch(try await manualMessage(), document: firstDocument)
            let repeated = try await fixture.dispatch(try await manualMessage(), document: firstDocument)
            let second = try await fixture.dispatch(try await manualMessage(), document: secondDocument)
            let worker = try await fixture.dispatch(try await manualMessage(), source: "worker")
            let repeatedWorker = try await fixture.dispatch(try await manualMessage(), source: "worker")
            XCTAssertEqual(repeated["admissionKind"] as? String, "coalesced")
            XCTAssertEqual(repeated["requestToken"] as? String, first["requestToken"] as? String)
            XCTAssertEqual(second["admissionKind"] as? String, "new")
            XCTAssertNotEqual(second["requestToken"] as? String, first["requestToken"] as? String)
            XCTAssertEqual(worker["admissionKind"] as? String, "new")
            XCTAssertEqual(repeatedWorker["admissionKind"] as? String, "coalesced")
            XCTAssertEqual(repeatedWorker["requestToken"] as? String, worker["requestToken"] as? String)
        }
    }

    func testPopupAdmissionDoesNotLaunchTheNativeHelper() async throws {
        try await withFixture { fixture in
            let message = try await fixture.connectionMessage()
            let response = try await fixture.dispatch(message, policy: .popup)
            XCTAssertEqual(response["approvalRequired"] as? Bool, true)
            XCTAssertEqual(fixture.calls.value, ["materialize"])
        }
    }

    func testPrivateDappRequestIsRejectedBeforeAdmission() async throws {
        try await withFixture { fixture in
            let message = try await fixture.connectionMessage()
            let result = try await fixture.dispatch(message, privateBrowsing: true)
            XCTAssertEqual(try canonical(result), try canonical([
                "id": 1, "name": "requestAccounts", "provider": "ethereum",
                "kind": "error", "approvalCommitted": false, "authorizationFailure": false,
                "error": ["code": 4200, "message": AuthorityMessages.testingEnglish[.privateBrowsingUnsupported]],
            ]))
            XCTAssertTrue(fixture.calls.value.isEmpty)
            guard case .available(let requests, _) = await fixture.bridge.listRecoveryRequests(profileIdentifier: nil) else {
                return XCTFail("Expected empty store")
            }
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testUnauthorizedDappResponsePreservesAuthorityAndCorrelation() async throws {
        try await withFixture { fixture in
            var message = try await fixture.connectionMessage()
            message["name"] = "signPersonalMessage"
            message["body"] = [
                "address": "0x0000000000000000000000000000000000000001",
                "chainId": "0x1", "object": ["data": "0x01"],
            ]
            let result = try await fixture.dispatch(message)
            guard case .snapshot(let authority) = await fixture.bridge.configurationSnapshot(
                configurationKey: fixture.origin, profileIdentifier: nil, includeNonceEpoch: false
            ) else { return XCTFail("Expected disconnected authority") }
            XCTAssertEqual(try canonical(result), try canonical([
                "id": 1,
                "response": [
                    "id": 1, "name": "signPersonalMessage", "provider": "ethereum",
                    "kind": "error", "approvalCommitted": false, "authorizationFailure": false,
                    "error": ["code": 4100, "message": AuthorityMessages.testingEnglish[.providerNotReady]],
                ],
                "state": authority.json,
            ]))
            XCTAssertEqual(fixture.bridgeCalls.value, ["enqueue"])
            XCTAssertTrue(fixture.calls.value.isEmpty)
            guard case .available(let requests, _) = await fixture.bridge.listRecoveryRequests(profileIdentifier: nil) else {
                return XCTFail("Expected empty store")
            }
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testShowApprovalRequiresTheStoredOriginAndProfile() async throws {
        try await withFixture { fixture in
            let admitted = try await fixture.dispatch(try await fixture.connectionMessage())
            let token = try XCTUnwrap(admitted["requestToken"] as? String)
            fixture.calls.value = []
            let wrongOrigin = fixture.command("showApproval", fields: [
                "configurationKey": "https://other.example", "requestToken": token,
            ])
            await assertFailure(.invalidMessage) { try await fixture.dispatch(wrongOrigin) }
            let correct = fixture.command("showApproval", fields: [
                "configurationKey": fixture.origin, "requestToken": token,
            ])
            await assertFailure(.invalidMessage) { try await fixture.dispatch(correct, profile: UUID()) }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            let opened = try await fixture.dispatch(correct)
            XCTAssertEqual(opened["opened"] as? Bool, true)
            XCTAssertEqual(fixture.calls.value, ["reconcile"])
        }
    }

    func testTerminalDeliveryAndAcknowledgementUseTheSameStoredResponse() async throws {
        try await withFixture { fixture in
            let admitted = try await fixture.dispatch(try await fixture.connectionMessage())
            let token = try XCTUnwrap(RequestToken(rawValue: admitted["requestToken"] as? String ?? ""))
            let handle = RequestHandle(id: 1, token: token, profileIdentifier: nil)
            let completed = await fixture.bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(completed, .persisted)
            let identity: [String: Any] = ["configurationKey": fixture.origin, "requestToken": token.rawValue]
            let poll = fixture.command("pollResponse", fields: identity.merging(["maintenance": "none"]) { _, new in new })
            let first = try await fixture.dispatch(poll)
            XCTAssertNotNil(first["response"])
            let acknowledgement = try await fixture.dispatch(fixture.command("acknowledgeResponse", fields: identity))
            XCTAssertEqual(acknowledgement["acknowledged"] as? Bool, true)
            let replay = try await fixture.dispatch(poll)
            XCTAssertEqual(try canonical(first["response"]), try canonical(replay["response"]))
            let release = fixture.command("releaseResponse", fields: identity)
            let replacement = NativeRequestContext.DocumentIdentity(tabID: 1, frameID: 0, documentID: nil,
                documentSession: String(repeating: "b", count: 32))
            let refused = try await fixture.dispatch(release, document: replacement)
            XCTAssertEqual(refused["missing"] as? Bool, true)
            let retained = try await fixture.dispatch(poll)
            XCTAssertEqual(try canonical(first["response"]), try canonical(retained["response"]))
            for _ in 0..<2 {
                let released = try await fixture.dispatch(release)
                XCTAssertEqual(try canonical(released), try canonical(["id": 1, "acknowledged": true]))
            }
            let retired = try await fixture.dispatch(poll)
            XCTAssertEqual(try canonical(retired), try canonical(["id": 1, "missing": true]))
        }
    }

    func testWorkerRecoveryProjectsOnlyOriginsAndManualHandlesAndMaintainsExecutionsSeparately() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            func admit(_ id: Int, origin: String, manual: Bool = false) async throws -> RequestHandle {
                var message = try await fixture.connectionMessage(origin: origin, profile: profile)
                message["id"] = id
                if manual {
                    message.removeValue(forKey: "approvalWindow")
                    message["provider"] = "unknown"
                    message["name"] = "switchAccount"
                    message["body"] = [String: Any]()
                }
                let accepted = try await fixture.dispatch(message, source: manual ? "worker" : "site", profile: profile, siteOrigin: origin)
                let token = try XCTUnwrap(accepted["requestToken"] as? String)
                return try XCTUnwrap(RequestHandle(id: id, requestToken: token, profileIdentifier: profile))
            }
            for id in 2...3 {
                let handle = try await admit(id, origin: fixture.origin)
                let result = await fixture.bridge.reject(handle: handle)
                XCTAssertEqual(result, .persisted)
            }
            let manualOrigin = "https://switch.example"
            let manual = try await admit(4, origin: manualOrigin, manual: true)
            let rejected = await fixture.bridge.reject(handle: manual)
            XCTAssertEqual(rejected, .persisted)
            let executing = try await admit(5, origin: "https://executing.example")
            guard case .claimed(let claim) = await fixture.bridge.claim(handle: executing) else {
                return XCTFail("Expected an active claim")
            }
            defer { claim.releaseUnapproved() }
            _ = try await admit(6, origin: "https://pending.example")
            fixture.hasAbsentExecutionOwner = { _ in
                XCTFail("An ordinary claim has no native execution owner")
                return false
            }
            fixture.bridgeCalls.value = []
            fixture.calls.value = []
            let manualReference: [String: Any] = [
                "id": manual.id, "requestToken": manual.requestToken, "configurationKey": manualOrigin,
            ]
            let expected: [String: Any] = [
                "id": 1, "active": true, "completedOrigins": [fixture.origin],
                "manual": [manualReference],
            ]
            let discovery = try await fixture.dispatch(fixture.command("getRecoveryRequests"), source: "worker", profile: profile)
            XCTAssertEqual(try canonical(discovery), try canonical(expected))
            XCTAssertEqual(fixture.bridgeCalls.value, ["recovery"])

            for policy in [NativeMessageDispatcher.ApprovalPolicy.popup, .native] {
                fixture.bridgeCalls.value = []
                let maintained = try await fixture.dispatch(fixture.command("maintainProfile"), policy: policy, source: "worker", profile: profile)
                XCTAssertEqual(try canonical(maintained), try canonical(expected))
                XCTAssertEqual(fixture.bridgeCalls.value, ["maintenance"])
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testNativeMaintenanceRefreshesOnceWhenAnOwnerExitsAndOnlyRetiresReleasedClaims() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            let admitted = try await fixture.dispatch(try await fixture.connectionMessage(profile: profile), profile: profile)
            let token = try XCTUnwrap(admitted["requestToken"] as? String)
            let nativeHandle = try XCTUnwrap(RequestHandle(id: 1, requestToken: token, profileIdentifier: profile))
            guard case .found(let snapshot) = await fixture.bridge.load(handle: nativeHandle) else {
                return XCTFail("Expected a native request")
            }
            let owner = try XCTUnwrap(NativeDeliveryOwner(
                runtimeInstanceIdentifier: UUID(), processIdentifier: 42, processStartDate: Date(),
                bundleURL: URL(fileURLWithPath: "/Fixture.app"), marketingVersion: "1.0", buildVersion: "1"
            ))
            let receipt = NativeDeliveryReceipt(nativeDeliveryNonce: snapshot.nativeDeliveryNonce, owner: owner)
            let recorded = await fixture.bridge.recordNativeDeliveryReceipt(
                handle: nativeHandle, nativeDeliveryNonce: receipt.nativeDeliveryNonce, owner: owner
            )
            XCTAssertEqual(recorded, .persisted)
            let account = WalletAccountDescriptor(walletID: "wallet", coin: .ethereum,
                normalizedAddress: "0x0000000000000000000000000000000000000042", derivationPath: "m/44'/60'/0'/0/0")
            let decision = DappApprovalDecision.accountSelection(.init(accounts: [account], ethereumNetwork: AuthorityTestNetworks.ethereum))
            let consent = try reviewConsentForTesting(snapshot: snapshot,
                action: reviewActionForTesting(binding: XCTUnwrap(snapshot.requestBinding), decision: decision),
                decision: decision, approvedAt: Date(), nativeReceipt: receipt)
            guard case .claimed(let nativeClaim) = await fixture.bridge.claimNativeExecution(consent: consent) else {
                return XCTFail("Expected a native claim")
            }
            defer { nativeClaim.releaseUnapproved() }
            let observations = LockedTestValue([NativeDeliveryOwner]())
            fixture.hasAbsentExecutionOwner = { owners in
                observations.withValue { $0.append(contentsOf: owners) }
                return false
            }
            fixture.bridgeCalls.value = []
            fixture.calls.value = []
            let expected: [String: Any] = ["id": 1, "active": true, "completedOrigins": [], "manual": []]
            let discovery = try await fixture.dispatch(fixture.command("getRecoveryRequests"), source: "worker", profile: profile)
            XCTAssertEqual(try canonical(discovery), try canonical(expected))
            XCTAssertEqual(fixture.bridgeCalls.value, ["recovery"])
            XCTAssertTrue(observations.value.isEmpty)

            for policy in [NativeMessageDispatcher.ApprovalPolicy.popup, .native] {
                fixture.bridgeCalls.value = []
                let maintained = try await fixture.dispatch(fixture.command("maintainProfile"), policy: policy, source: "worker", profile: profile)
                XCTAssertEqual(try canonical(maintained), try canonical(expected))
                XCTAssertEqual(fixture.bridgeCalls.value, ["maintenance"])
                XCTAssertEqual(observations.value, policy == .native ? [owner] : [])
            }
            fixture.hasAbsentExecutionOwner = { _ in true }
            fixture.bridgeCalls.value = []
            let held = try await fixture.dispatch(fixture.command("maintainProfile"), source: "worker", profile: profile)
            XCTAssertEqual(try canonical(held), try canonical(expected))
            XCTAssertEqual(fixture.bridgeCalls.value, ["maintenance", "recovery"])

            fixture.hasAbsentExecutionOwner = { _ in
                nativeClaim.releaseUnapproved()
                return true
            }
            fixture.bridgeCalls.value = []
            let recovered = try await fixture.dispatch(fixture.command("maintainProfile"), source: "worker", profile: profile)
            let afterExit: [String: Any] = ["id": 1, "active": false, "completedOrigins": [fixture.origin], "manual": []]
            XCTAssertEqual(try canonical(recovered), try canonical(afterExit))
            XCTAssertEqual(fixture.bridgeCalls.value, ["maintenance", "recovery"])
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testRPCResponseIsProjectedAndCorrelatedWithoutLeakingUpstreamFields() async throws {
        try await withFixture { fixture in
            let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_blockNumber\",\"params\":[]}"
            let result = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
            XCTAssertEqual(result["result"] as? String, "0x1")
            XCTAssertNil(result["privateUpstreamField"])
            XCTAssertEqual(fixture.calls.value, ["rpc"])
        }
    }

    func testRPCRejectsValidatedResponseForAnotherRequest() async throws {
        try await withFixture(rpcOperation: { _, execution in
            try execution.markDispatched()
            return RPCResponseToExtension(upstream: ["id": 2, "result": "wrong request"], expectedResponseID: 2)!
        }) { fixture in
            let response = try await fixture.dispatch(fixture.command("rpc", fields: [
                "chainId": "0x1", "body": #"{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber"}"#,
            ]))
            XCTAssertEqual(response["id"] as? Int, 1)
            XCTAssertNil(response["result"])
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32_603)
            let data = try XCTUnwrap(error["data"] as? [String: Any])
            XCTAssertEqual(data["reason"] as? String, "transport")
            XCTAssertEqual(data["dispatched"] as? Bool, true)
        }
    }

    func testRPCAdmissionRejectsMalformedAndProhibitedBodiesBeforeNetworkLookup() async throws {
        try await withFixture { fixture in
            let bodies: [(String, Int)] = [
                ("{", -32_700),
                ("{}", -32_600),
                (#"[{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber"}]"#, -32_600),
                (#"{"jsonrpc":"2.0","method":"eth_blockNumber"}"#, -32_600),
                (#"{"jsonrpc":"2.0","id":true,"method":"eth_blockNumber"}"#, -32_600),
                (#"{"jsonrpc":"2.0","id":2,"method":"eth_blockNumber"}"#, -32_600),
                (#"{"jsonrpc":"2.0","id":1,"method":"eth_sendTransaction"}"#, 4_200),
                (#"{"jsonrpc":"2.0","id":1,"method":"  ADMIN_addPeer  "}"#, 4_200),
                (#"{"jsonrpc":"2.0","id":1,"method":"debug_setHead"}"#, 4_200),
            ]
            for (body, code) in bodies {
                let response = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
                let error = try XCTUnwrap(response["error"] as? [String: Any])
                XCTAssertEqual(response["id"] as? Int, 1)
                XCTAssertEqual(error["code"] as? Int, code)
                XCTAssertEqual((error["data"] as? [String: Any])?["dispatched"] as? Bool, false)
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertEqual(fixture.rpcNetworkCalls.value, 0)
        }
    }

    func testRPCUsesItsOwnRequestLimitInsteadOfTheApprovalPayloadLimit() async throws {
        try await withFixture { fixture in
            let payload: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "vendor_simulate",
                "params": ["input": String(repeating: "x", count: ExtensionBridge.maximumPayloadBytes + 1)],
            ]
            let body = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            let response = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
            XCTAssertEqual(response["result"] as? String, "0x1")
            XCTAssertEqual(fixture.calls.value, ["rpc"])
        }
        var limits = SafariRPCLimits.live
        limits.maximumRequestBytes = 128
        try await withFixture(rpcLimits: limits) { fixture in
            let response = try await fixture.dispatch(fixture.command("rpc", fields: [
                "chainId": "0x1", "body": String(repeating: "x", count: 129),
            ]))
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32_005)
            XCTAssertEqual((error["data"] as? [String: Any])?["reason"] as? String, "request_too_large")
            XCTAssertEqual(fixture.rpcNetworkCalls.value, 0)
        }
    }

    func testPrivilegedRPCAliasesNeverReachEndpointAuthorizationOrNetwork() async throws {
        try await withFixture { fixture in
            for method in [
                "eth_resend", "parity_postTransaction", "debug_deleteChainSlice", "debug_resetHead",
                "debug_verbosity", "debug_vmodule", "eth_sendTransactionSync",
                "debug_clearTxpool", "tenderly_setBalance", "tenderly_addBalance",
                "debug_insertReceipts", "debug_migrateReceipts",
                "testing_commitBlockV1",
                "parity_postSign", "parity_signMessage", "parity_setMode",
                "parity_acceptNonReservedPeers", "parity_addReservedPeer", "parity_dropNonReservedPeers",
                "parity_executeUpgrade", "parity_removeReservedPeer", "parity_setAuthor", "parity_setChain",
                "parity_setEngineSigner", "parity_setExtraData", "parity_setGasCeilTarget", "parity_setGasFloorTarget",
                "parity_setMaxTransactionGas", "parity_setMinGasPrice", "parity_setTransactionsLimit",
                "parity_changePassword", "parity_deriveAddressHash", "parity_deriveAddressIndex", "parity_importGethAccounts",
                "parity_killAccount", "parity_newAccountFromPhrase", "parity_newAccountFromSecret", "parity_newAccountFromWallet",
                "parity_removeAddress", "parity_setAccountMeta", "parity_setAccountName", "parity_changeVault",
                "parity_changeVaultPassword", "parity_closeVault", "parity_newVault", "parity_openVault", "parity_setVaultMeta",
                "parity_hardwarePinMatrixAck", "parity_removeTransaction", "parity_exportAccount", "parity_testPassword",
                "parity_decryptMessage",
            ] {
                for variant in [method, " \n" + method.uppercased() + "\t"] {
                    let payload: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": variant, "params": []]
                    let body = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                    let response = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
                    let error = try XCTUnwrap(response["error"] as? [String: Any])
                    let data = try XCTUnwrap(error["data"] as? [String: Any])
                    XCTAssertEqual(response["id"] as? Int, 1)
                    XCTAssertEqual(error["code"] as? Int, 4_200, variant)
                    XCTAssertEqual(data["reason"] as? String, "prohibited_method", variant)
                    XCTAssertEqual(data["dispatched"] as? Bool, false, variant)
                }
            }
            XCTAssertEqual(fixture.rpcNetworkCalls.value, 0)
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testBadBlockFileOutputIsRejectedBeforeNetworkWhileReadsAreForwarded() async throws {
        try await withFixture { fixture in
            let writes: [Any] = [["/tmp/bad-blocks.json"], ["file": "/tmp/bad-blocks.json"]]
            for method in ["debug_getBadBlocks", " \nDEBUG_GETBADBLOCKS\t"] {
                for params in writes {
                    let payload: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
                    let body = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                    let response = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
                    let error = try XCTUnwrap(response["error"] as? [String: Any])
                    let data = try XCTUnwrap(error["data"] as? [String: Any])
                    XCTAssertEqual(response["id"] as? Int, 1)
                    XCTAssertEqual(error["code"] as? Int, 4_200)
                    XCTAssertEqual(data["reason"] as? String, "prohibited_method")
                    XCTAssertEqual(data["dispatched"] as? Bool, false)
                }
            }
            XCTAssertEqual(fixture.rpcNetworkCalls.value, 0)
            XCTAssertTrue(fixture.calls.value.isEmpty)

            let reads: [Any?] = [nil, NSNull(), [Any](), [NSNull()]]
            for params in reads {
                var payload: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "debug_getBadBlocks"]
                payload["params"] = params
                let body = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                let response = try await fixture.dispatch(fixture.command("rpc", fields: ["chainId": "0x1", "body": body]))
                XCTAssertEqual(response["result"] as? String, "0x1")
            }
            XCTAssertEqual(fixture.rpcNetworkCalls.value, reads.count)
            XCTAssertEqual(fixture.calls.value, Array(repeating: "rpc", count: reads.count))
        }
    }

    func testUnavailableRPCEndpointReturnsTransportFailureWithoutDispatching() async throws {
        try await withFixture { fixture in
            fixture.rpcNetworkAvailable = false
            let response = try await fixture.dispatch(fixture.command("rpc", fields: [
                "chainId": "0x1", "body": #"{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber"}"#,
            ]))
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, -32_603)
            let data = try XCTUnwrap(error["data"] as? [String: Any])
            XCTAssertEqual(data["reason"] as? String, "transport")
            XCTAssertEqual(data["dispatched"] as? Bool, false)
            XCTAssertEqual(fixture.rpcNetworkCalls.value, 1)
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testSaturatedRPCDoesNotBlockApprovalRejectionOrRecovery() async throws {
        let started = TestGate<Void>()
        let release = TestGate<Void>()
        var limits = SafariRPCLimits.live
        limits.maximumActiveRequests = 1
        limits.maximumActivePerOrigin = 1
        limits.maximumOutstandingRequests = 1
        limits.maximumOutstandingPerOrigin = 1
        try await withFixture(rpcLimits: limits, rpcOperation: { request, execution in
            try execution.markDispatched()
            started.resolve(())
            await release.wait()
            return RPCResponseToExtension(upstream: ["id": request.id, "result": "0x1"], expectedResponseID: request.id)!
        }) { fixture in
            let rpc = fixture.command("rpc", fields: [
                "chainId": "0x1", "body": #"{"jsonrpc":"2.0","id":1,"method":"eth_blockNumber"}"#,
            ])
            let pending = Task {
                let response = try await fixture.dispatch(rpc)
                return try XCTUnwrap(WireProtocol.JSONObject(response))
            }
            defer { release.resolve(()) }
            await started.wait()
            let busy = try await fixture.dispatch(rpc)
            XCTAssertEqual((busy["error"] as? [String: Any])?["code"] as? Int, -32_005)

            let admission = try await fixture.dispatch(try await fixture.connectionMessage())
            let token = try XCTUnwrap(admission["requestToken"] as? String)
            guard let requestToken = RequestToken(rawValue: token) else {
                return XCTFail("Expected request token")
            }
            let handle = RequestHandle(id: 1, token: requestToken, profileIdentifier: nil)
            let rejected = await fixture.bridge.reject(handle: handle)
            XCTAssertEqual(rejected, .persisted)
            let recovery = try await fixture.dispatch(fixture.command("getRecoveryRequests"), source: "worker")
            XCTAssertNotNil(recovery["completedOrigins"])
            let polled = try await fixture.dispatch(fixture.command("pollResponse", fields: [
                "configurationKey": fixture.origin, "requestToken": token, "maintenance": "none",
            ]))
            XCTAssertNotNil(polled["response"])
            XCTAssertTrue(fixture.calls.value.contains("materialize"))
            release.resolve(())
            let completedRPC = try await pending.value
            XCTAssertEqual(completedRPC["result"] as? String, "0x1")
        }
    }

    func testSiteIdentityMismatchesNeverReachDependencies() async throws {
        try await withFixture { fixture in
            let origin = "https://other.example"
            let token = "00000000-0000-4000-8000-000000000001"
            let identity: [String: Any] = ["configurationKey": origin, "requestToken": token]
            var dapp = try await fixture.connectionMessage()
            dapp["host"] = "other.example"
            dapp["configurationKey"] = origin
            let authority = try XCTUnwrap(dapp["authority"])
            let messages = [
                dapp,
                fixture.command("getLatestConfiguration", fields: ["configurationKey": origin]),
                fixture.command("disconnect", fields: [
                    "configurationKey": origin, "provider": "ethereum", "authority": authority,
                    "attempt": String(repeating: "a", count: 32),
                ]),
                fixture.command("pollResponse", fields: identity.merging(["maintenance": "interactive"]) { _, new in new }),
                fixture.command("acknowledgeResponse", fields: identity),
                fixture.command("confirmResponse", fields: identity),
                fixture.command("releaseResponse", fields: identity),
                fixture.command("showApproval", fields: identity),
            ]
            for message in messages {
                await assertFailure(.invalidMessage) { try await fixture.dispatch(message) }
            }
            var wrongHost = try await fixture.connectionMessage()
            wrongHost["host"] = "other.example"
            await assertFailure(.invalidMessage) { try await fixture.dispatch(wrongHost) }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    func testOrdinaryDappRequestsAndRPCRequireSiteContext() async throws {
        try await withFixture { fixture in
            let ethereum = try await fixture.connectionMessage()
            var solana = ethereum
            solana["provider"] = "solana"
            solana["name"] = "connect"
            solana["body"] = ["publicKey": "", "object": ["params": [String: Any]()]]
            let rpc = fixture.command("rpc", fields: [
                "chainId": "0x1", "body": "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_blockNumber\",\"params\":[]}",
            ])
            for message in [ethereum, solana] {
                XCTAssertNotNil(WireProtocol.object(.dappRequest, value: message))
                XCTAssertNotNil(SafariRequest(json: message))
            }
            for source in ["popup", "worker"] {
                for message in [ethereum, solana, rpc] {
                    await assertFailure(.invalidMessage) { try await fixture.dispatch(message, source: source) }
                }
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    func testSourceRolesRejectUnrelatedOperationsBeforeSideEffects() async throws {
        try await withFixture { fixture in
            let connection = try await fixture.connectionMessage()
            let disconnect = fixture.command("disconnect", fields: [
                "configurationKey": fixture.origin, "provider": "ethereum",
                "authority": try XCTUnwrap(connection["authority"]), "attempt": String(repeating: "a", count: 32),
            ])
            let identity: [String: Any] = [
                "configurationKey": fixture.origin, "requestToken": "00000000-0000-4000-8000-000000000001",
            ]
            let show = fixture.command("showApproval", fields: identity)
            let release = fixture.command("releaseResponse", fields: identity)
            let poll = fixture.command("pollResponse", fields: identity.merging(["maintenance": "interactive"]) { _, new in new })
            for (source, message) in [
                ("site", fixture.command("getRecoveryRequests")),
                ("popup", fixture.command("getRecoveryRequests")),
                ("site", fixture.command("maintainProfile")),
                ("popup", fixture.command("maintainProfile")),
                ("worker", release), ("popup", release),
                ("worker", poll), ("popup", poll),
                ("site", fixture.command("getPendingRequests")),
                ("worker", fixture.command("getPendingRequests")),
                ("site", fixture.command("openApp")),
                ("popup", fixture.command("openApp")),
                ("worker", disconnect), ("popup", disconnect), ("popup", show),
            ] {
                await assertFailure(.invalidMessage) { try await fixture.dispatch(message, source: source) }
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    func testOnlyNormalWorkerCanTakeAndAcknowledgeConfigurationChangesForItsProfile() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            let connection = try await fixture.connectionMessage(profile: profile)
            let disconnect = fixture.command("disconnect", fields: [
                "configurationKey": fixture.origin, "provider": "ethereum",
                "authority": try XCTUnwrap(connection["authority"]), "attempt": String(repeating: "a", count: 32),
            ])
            let revoked = try await fixture.dispatch(disconnect, profile: profile)
            XCTAssertEqual(revoked["revoked"] as? Bool, true)
            let discovery = fixture.command("getRecoveryRequests")
            let pending = try await fixture.dispatch(discovery, source: "worker", profile: profile)
            XCTAssertEqual(pending["active"] as? Bool, false)
            XCTAssertEqual(pending["hasNotifications"] as? Bool, true)
            let cycleToken = String(repeating: "c", count: 32)
            let take = fixture.command("takeConfigurationNotifications", fields: [
                "includeRetries": false, "cycleToken": cycleToken,
            ])
            let other = try await fixture.dispatch(take, source: "worker")
            XCTAssertEqual((other["notifications"] as? [[String: String]])?.count, 0)
            let reply = try await fixture.dispatch(take, source: "worker", profile: profile)
            let items = try XCTUnwrap(reply["notifications"] as? [[String: String]])
            XCTAssertEqual(items.count, 1)
            let token = try XCTUnwrap(items.first?["token"])
            XCTAssertNotNil(RequestToken(rawValue: token))
            XCTAssertEqual(items, [["configurationKey": fixture.origin, "token": token]])
            let retry = fixture.command("takeConfigurationNotifications", fields: [
                "includeRetries": true, "cycleToken": cycleToken,
            ])
            let repeated = try await fixture.dispatch(retry, source: "worker", profile: profile)
            XCTAssertEqual((repeated["notifications"] as? [[String: String]])?.count, 0)
            let ack = fixture.command("acknowledgeConfigurationNotifications", fields: ["tokens": [token]])
            fixture.bridgeCalls.value = []
            for command in [take, ack] {
                for source in ["site", "popup"] {
                    await assertFailure(.invalidMessage) {
                        try await fixture.dispatch(command, source: source, profile: profile)
                    }
                }
                await assertFailure(.unsupportedOperation) {
                    try await fixture.dispatch(command, source: "worker", privateBrowsing: true, profile: profile)
                }
            }
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
            let confirmed = try await fixture.dispatch(ack, source: "worker", profile: profile)
            XCTAssertEqual(confirmed["acknowledged"] as? Bool, true)
            let empty = try await fixture.dispatch(discovery, source: "worker", profile: profile)
            XCTAssertNil(empty["hasNotifications"])
        }
    }

    func testRecoveryAndPopupCompletionKeepStoredOriginsAndOSProfiles() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            let queuedOrigin = "https://queued.example"
            let message = try await fixture.connectionMessage(origin: queuedOrigin, profile: profile)
            let admitted = try await fixture.dispatch(message, profile: profile, siteOrigin: queuedOrigin)
            let token = try XCTUnwrap(RequestToken(rawValue: admitted["requestToken"] as? String ?? ""))
            let handle = RequestHandle(id: 1, token: token, profileIdentifier: profile)
            let completion = await fixture.bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
            XCTAssertEqual(completion, .persisted)
            let identity: [String: Any] = ["configurationKey": queuedOrigin, "requestToken": token.rawValue]
            for source in ["worker", "popup"] {
                let configuration = try await fixture.dispatch(fixture.command("getLatestConfiguration", fields: [
                    "configurationKey": queuedOrigin,
                ]), source: source, profile: profile)
                XCTAssertNotNil(configuration["state"])
                await assertFailure(.invalidMessage) {
                    try await fixture.dispatch(fixture.command("pollResponse", fields:
                        identity.merging(["maintenance": "none"]) { _, new in new }), source: source, profile: profile)
                }
                let poll = fixture.command("confirmResponse", fields: identity)
                let missing = try await fixture.dispatch(poll, source: source)
                XCTAssertEqual(missing["missing"] as? Bool, true)
                let completed = try await fixture.dispatch(poll, source: source, profile: profile)
                XCTAssertEqual(completed["ready"] as? Bool, true)
                XCTAssertNil(completed["response"])
                XCTAssertNil(completed["state"])
                let acknowledgement = try await fixture.dispatch(
                    fixture.command("acknowledgeResponse", fields: identity), source: source, profile: profile
                )
                XCTAssertEqual(acknowledgement["acknowledged"] as? Bool, true)
            }
            let recovery = try await fixture.dispatch(fixture.command("getRecoveryRequests"), source: "worker", profile: profile)
            XCTAssertNotNil(recovery["completedOrigins"])
        }
    }

    func testPopupCompletionBatchReturnsOrderedStatusesAndPreservesDocumentResponses() async throws {
        try await withFixture { fixture in
            let profile = UUID()
            let origins = [fixture.origin, "https://second.example", "https://pending.example"]
            var handles = [RequestHandle]()
            for origin in origins {
                let message = try await fixture.connectionMessage(origin: origin, profile: profile)
                let admission = try await fixture.dispatch(message, policy: .popup, profile: profile, siteOrigin: origin)
                let token = try XCTUnwrap(RequestToken(rawValue: admission["requestToken"] as? String ?? ""))
                handles.append(RequestHandle(id: 1, token: token, profileIdentifier: profile))
            }
            for handle in handles.prefix(2) {
                let completion = await fixture.bridge.completeImmediate(handle: handle, resolution: .failure(.userRejected))
                XCTAssertEqual(completion, .persisted)
            }
            let missing = UUID().uuidString.lowercased()
            let items: [[String: Any]] = [
                ["id": 1, "requestToken": handles[1].requestToken, "configurationKey": origins[1]],
                ["id": 1, "requestToken": handles[2].requestToken, "configurationKey": origins[2]],
                ["id": 1, "requestToken": missing, "configurationKey": origins[0]],
                ["id": 1, "requestToken": handles[0].requestToken, "configurationKey": origins[0]],
            ]
            var batch = fixture.command("applyCompletedResponses", fields: ["items": items])
            batch["id"] = 99
            fixture.calls.value = []
            fixture.bridgeCalls.value = []
            let foreign = try await fixture.dispatch(batch, policy: .popup, source: "popup", profile: UUID())
            let foreignResults = try XCTUnwrap(foreign["results"] as? [[String: String]])
            XCTAssertEqual(foreignResults.compactMap { $0["status"] }, Array(repeating: "missing", count: items.count))
            let results = [
                ["requestToken": handles[1].requestToken, "status": "applied"],
                ["requestToken": handles[2].requestToken, "status": "pending"],
                ["requestToken": missing, "status": "missing"],
                ["requestToken": handles[0].requestToken, "status": "applied"],
            ]
            for _ in 0..<2 {
                let reply = try await fixture.dispatch(batch, policy: .popup, source: "popup", profile: profile)
                XCTAssertEqual(try canonical(reply), try canonical(["id": 99, "results": results] as [String: Any]))
            }
            XCTAssertEqual(fixture.bridgeCalls.value, Array(repeating: "applyCompletedResponses", count: 3))
            guard case .available(let queue) = await fixture.bridge.list(profileIdentifier: profile) else { return XCTFail() }
            XCTAssertEqual(Array(queue.keys), [handles[2]])
            for index in 0..<2 {
                let poll = fixture.command("pollResponse", fields: [
                    "configurationKey": origins[index], "requestToken": handles[index].requestToken, "maintenance": "none",
                ])
                let reply = try await fixture.dispatch(poll, policy: .popup, profile: profile, siteOrigin: origins[index])
                let response = try XCTUnwrap(reply["response"] as? [String: Any])
                XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, 4001)
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testCompletionBatchRequiresNormalPopupContextAndPolicy() async throws {
        try await withFixture { fixture in
            let item: [String: Any] = ["id": 7, "configurationKey": fixture.origin, "requestToken": UUID().uuidString.lowercased()]
            let batch = fixture.command("applyCompletedResponses", fields: ["items": [item]])
            for source in ["worker", "site"] {
                await assertFailure(.invalidMessage) { try await fixture.dispatch(batch, policy: .popup, source: source) }
            }
            await assertFailure(.invalidMessage) {
                try await fixture.dispatch(batch, policy: .popup, source: "popup", privateBrowsing: true)
            }
            await assertFailure(.unsupportedOperation) { try await fixture.dispatch(batch, policy: .native, source: "popup") }
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
            XCTAssertTrue(fixture.calls.value.isEmpty)
        }
    }

    func testWorkerToolbarManualSwitchPresentsOnlyOnFocus() async throws {
        try await withFixture { fixture in
            var message = try await fixture.connectionMessage()
            message.removeValue(forKey: "approvalWindow")
            message["provider"] = "unknown"
            message["name"] = "switchAccount"
            message["body"] = [String: Any]()
            let admitted = try await fixture.dispatch(message, source: "worker")
            XCTAssertEqual(fixture.calls.value, ["materialize"])
            let token = try XCTUnwrap(admitted["requestToken"] as? String)
            fixture.bridgeCalls.value = []
            let focused = try await fixture.dispatch(fixture.command("showApproval", fields: [
                "configurationKey": fixture.origin, "requestToken": token,
            ]), source: "worker")
            XCTAssertEqual(focused["opened"] as? Bool, true)
            XCTAssertEqual(fixture.bridgeCalls.value, ["observeDelivery"])
            XCTAssertEqual(fixture.calls.value, ["materialize", "reconcile"])
        }
    }

    func testPrivateContextsCannotPerformWalletWork() async throws {
        try await withFixture { fixture in
            let connection = try await fixture.connectionMessage()
            let identity: [String: Any] = [
                "configurationKey": fixture.origin, "requestToken": "00000000-0000-4000-8000-000000000001",
            ]
            for source in ["site", "popup", "worker"] {
                for message in [
                    fixture.command("getLatestConfiguration", fields: ["configurationKey": fixture.origin]),
                    fixture.command("confirmResponse", fields: identity),
                    fixture.command("acknowledgeResponse", fields: identity),
                ] {
                    await assertFailure(.unsupportedOperation) {
                        try await fixture.dispatch(message, source: source, privateBrowsing: true)
                    }
                }
            }
            for message in [
                fixture.command("pollResponse", fields: identity.merging(["maintenance": "none"]) { _, new in new }),
                fixture.command("releaseResponse", fields: identity),
                fixture.command("rpc", fields: ["chainId": "0x1", "body": "{}"]),
                fixture.command("disconnect", fields: [
                    "configurationKey": fixture.origin, "provider": "ethereum",
                    "authority": try XCTUnwrap(connection["authority"]), "attempt": String(repeating: "a", count: 32),
                ]),
                fixture.command("showApproval", fields: identity),
            ] {
                await assertFailure(.unsupportedOperation) { try await fixture.dispatch(message, privateBrowsing: true) }
            }
            await assertFailure(.unsupportedOperation) {
                try await fixture.dispatch(fixture.command("getRecoveryRequests"), source: "worker", privateBrowsing: true)
            }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    func testWirePayloadCannotSelectTheNativeProfile() async throws {
        try await withFixture { fixture in
            var message = fixture.command("getLatestConfiguration", fields: ["configurationKey": fixture.origin])
            message["profileIdentifier"] = UUID().uuidString
            await assertFailure(.invalidMessage) { try await fixture.dispatch(message, profile: UUID()) }
            XCTAssertTrue(fixture.calls.value.isEmpty)
            XCTAssertTrue(fixture.bridgeCalls.value.isEmpty)
        }
    }

    private func assertFailure(
        _ expected: NativeMessageDispatcher.Error,
        operation: () async throws -> [String: Any]
    ) async {
        do { _ = try await operation(); XCTFail("Expected dispatcher failure") }
        catch NativeIngressGate.Failure.invalidMessage { XCTAssertEqual(expected, .invalidMessage) }
        catch { XCTAssertEqual(error as? NativeMessageDispatcher.Error, expected) }
    }

    private func canonical(_ value: Any?) throws -> Data {
        try JSONSerialization.data(withJSONObject: XCTUnwrap(value), options: [.sortedKeys, .fragmentsAllowed])
    }

    private func withFixture(
        rpcLimits: SafariRPCLimits = .live,
        rpcOperation: SafariRPCService.Operation? = nil,
        ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution = { _ in .unavailable },
        resolveImmediate: @escaping ExtensionRequestExecution.ResolveImmediate = { $0.response(for: $1) },
        _ operation: (Fixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dispatcher-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await operation(Fixture(root: root, rpcLimits: rpcLimits, rpcOperation: rpcOperation,
            ethereumNetworkResolver: ethereumNetworkResolver, resolveImmediate: resolveImmediate))
    }

    private final class Fixture {
        let origin = "https://wallet.example"
        let ingressGate = NativeIngressGate()
        let bridge: ExtensionBridge
        let calls = LockedTestValue([String]())
        let bridgeCalls = LockedTestValue([String]())
        var hasAbsentExecutionOwner: @Sendable ([NativeDeliveryOwner]) async -> Bool = { _ in false }
        let rpcNetworkCalls = LockedTestValue(0)
        var rpcNetworkAvailable = true
        let rpcService: SafariRPCService
        let rpcOperation: SafariRPCService.Operation?
        var admission: DappRequestAdmission?

        init(root: URL, rpcLimits: SafariRPCLimits, rpcOperation: SafariRPCService.Operation?,
             ethereumNetworkResolver: @escaping @Sendable (Int) -> ApprovalNetworkResolution,
             resolveImmediate: @escaping ExtensionRequestExecution.ResolveImmediate) {
            bridge = ExtensionBridge(store: ExtensionRequestFileStore(rootURL: root, directoryBoundary: root,
                dependencies: .init(messages: .testingEnglish, ethereumNetworkResolver: ethereumNetworkResolver,
                    resolveImmediate: resolveImmediate)))
            rpcService = SafariRPCService(limits: rpcLimits)
            self.rpcOperation = rpcOperation
        }

        func command(_ subject: String, fields: [String: Any] = [:]) -> [String: Any] {
            fields.merging(["id": 1, "subject": subject, "workflowVersion": ExtensionBridge.workflowVersion]) { _, new in new }
        }

        func connectionMessage(origin requestedOrigin: String? = nil, profile: UUID? = nil) async throws -> [String: Any] {
            let origin = requestedOrigin ?? self.origin
            guard case .snapshot(let authority) = await bridge.configurationSnapshot(configurationKey: origin, profileIdentifier: profile) else {
                throw CocoaError(.fileReadUnknown)
            }
            let deadline = Int(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000)
            return ["id": 1, "name": "requestAccounts", "provider": "ethereum", "host": try XCTUnwrap(URL(string: origin)?.host),
                "configurationKey": origin, "authority": authority.version.json,
                "enqueueAttempt": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                "admissionDeadline": deadline, "approvalWindow": ["deadline": deadline, "remaining": 60_000],
                "workflowVersion": ExtensionBridge.workflowVersion, "body": ["address": "", "chainId": "0x1"]]
        }

        func dispatch(
            _ message: [String: Any], policy: NativeMessageDispatcher.ApprovalPolicy = .native,
            source: String = "site", privateBrowsing: Bool = false, profile: UUID? = nil,
            siteOrigin: String? = nil,
            document: NativeRequestContext.DocumentIdentity = .init(tabID: 1, frameID: 0,
                documentID: nil, documentSession: "0123456789abcdef0123456789abcdef")
        ) async throws -> [String: Any] {
            let calls = calls
            let bridge = bridge
            let bridgeCalls = bridgeCalls
            let rpcNetworkCalls = rpcNetworkCalls
            let rpcNetworkAvailable = rpcNetworkAvailable
            let rpcOperation = rpcOperation
            let admission = admission
            let popup: @Sendable () -> PopupResponse = {
                .queue(.init(currentRequest: nil, pendingCount: 0, currentReviewPending: false,
                             completedResponses: [], strings: Strings.popup, layoutDirection: .ltr))
            }
            let rpc = PublicRPCForwarder(service: rpcService,
                network: { chain in
                    rpcNetworkCalls.withValue { $0 += 1 }
                    guard rpcNetworkAvailable else { return nil }
                    return .init(network: EthereumNetwork(chainId: chain, name: "Fixture", symbol: "ETH",
                        nativeCurrencyDecimals: 18,
                        rpcEndpoint: .unauthenticated(URL(string: "https://rpc.example")!),
                        isTestnet: true, mightShowPrice: false, explorer: nil), source: .custom)
                },
                send: { _, request, execution in
                    if let rpcOperation { return try await rpcOperation(request, execution) }
                    try execution.markDispatched()
                    calls.withValue { $0.append("rpc") }
                    return RPCResponseToExtension(
                        upstream: ["id": request.id, "result": "0x1", "privateUpstreamField": "discard"],
                        expectedResponseID: request.id
                    )!
                }
            )
            let dispatcher = NativeMessageDispatcher(policy: policy, dependencies: .init(
                bridge: TrackingBridge(bridge: bridge, calls: bridgeCalls),
                materialize: { handle in
                    calls.withValue { $0.append("materialize") }
                    if let admission { return await admission.materialize(handle: handle) }
                    return .approvalRequired
                },
                reconcile: { _, _ in calls.withValue { $0.append("reconcile") }; return .opened },
                hasAbsentExecutionOwner: hasAbsentExecutionOwner,
                pollResponse: { handle, origin, _, document in
                    bridgeCalls.withValue { $0.append("poll") }
                    return await bridge.prepareResponseDelivery(handle: handle, configurationKey: origin, document: document)
                },
                rpc: rpc,
                popup: { _, _ in calls.withValue { $0.append("popup") }; return popup() },
                privatePopup: { _ in calls.withValue { $0.append("privatePopup") }; return popup() },
                openApp: { calls.withValue { $0.append("open") }; return true },
                invalidateNetworkCache: { calls.withValue { $0.append("invalidate") } }
            ), messages: .testingEnglish)
            var transportContext: [String: Any] = ["source": source, "privateBrowsing": privateBrowsing]
            if source == "site" {
                let origin = siteOrigin ?? self.origin
                transportContext["site"] = ["host": try XCTUnwrap(URL(string: origin)?.host), "configurationKey": origin]
                var documentFields: [String: Any] = ["tabId": document.tabID, "frameId": document.frameID,
                    "documentSession": document.documentSession]
                documentFields["documentId"] = document.documentID
                transportContext["document"] = documentFields
            }
            var transport = message
            transport[WireProtocol.nativeContextKey] = transportContext
            do {
                let ingress = try ingressGate.admit(transport, profileIdentifier: profile)
                defer { ingress.finish() }
                return try await dispatcher.dispatch(ingress).json
            } catch NativeIngressGate.Failure.rejected(let rejection) {
                return try XCTUnwrap(rejection.response).json
            }
        }
    }

    private final class TrackingBridge: NativeMessageBridge {
        let bridge: ExtensionBridge
        let calls: LockedTestValue<[String]>

        init(bridge: ExtensionBridge, calls: LockedTestValue<[String]>) {
            self.bridge = bridge
            self.calls = calls
        }

        func enqueue(ingress: ExtensionBridge.Ingress, profileIdentifier: UUID?, privateBrowsing: Bool) async -> ExtensionBridge.EnqueueResult {
            calls.withValue { $0.append("enqueue") }
            return await bridge.enqueue(ingress: ingress, profileIdentifier: profileIdentifier, privateBrowsing: privateBrowsing)
        }

        func configurationSnapshot(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) async -> ExtensionBridge.AuthorityReadResult {
            calls.withValue { $0.append("configuration") }
            return await bridge.configurationSnapshot(configurationKey: configurationKey, profileIdentifier: profileIdentifier, includeNonceEpoch: includeNonceEpoch)
        }

        func revoke(configurationKey: String, provider: InpageProvider, attempt: String,
                    expected: RequestAuthorityVersion, profileIdentifier: UUID?) async -> ExtensionBridge.AuthorityMutationResult {
            calls.withValue { $0.append("revoke") }
            return await bridge.revoke(configurationKey: configurationKey, provider: provider, attempt: attempt,
                                       expected: expected, profileIdentifier: profileIdentifier)
        }

        func confirmResponseStatus(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseStatusResult {
            calls.withValue { $0.append("confirm") }
            return await bridge.confirmResponseStatus(handle: handle, configurationKey: configurationKey, access: access)
        }

        func applyCompletedResponses(_ items: [InternalSafariRequest.CompletionIdentity], profileIdentifier: UUID?) async -> [ExtensionBridge.CompletionResult]? {
            calls.withValue { $0.append("applyCompletedResponses") }
            return await bridge.applyCompletedResponses(items, profileIdentifier: profileIdentifier)
        }

        func releaseResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult {
            calls.withValue { $0.append("release") }
            return await bridge.releaseResponse(handle: handle, configurationKey: configurationKey, access: access)
        }

        func takeConfigurationNotifications(
            profileIdentifier: UUID?,
            includeRetries: Bool,
            cycleToken: String
        ) async -> [ConfigurationNotification]? {
            calls.withValue { $0.append("notifications") }
            return await bridge.takeConfigurationNotifications(
                profileIdentifier: profileIdentifier,
                includeRetries: includeRetries,
                cycleToken: cycleToken
            )
        }

        func acknowledgeConfigurationNotifications(_ tokens: [UUID], profileIdentifier: UUID?) async -> ExtensionBridge.StoreMutationResult {
            calls.withValue { $0.append("notifications") }
            return await bridge.acknowledgeConfigurationNotifications(tokens, profileIdentifier: profileIdentifier)
        }

        func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool) async -> ExtensionBridge.RecoveryRequestsResult {
            calls.withValue { $0.append(maintaining ? "maintenance" : "recovery") }
            return await bridge.listRecoveryRequests(profileIdentifier: profileIdentifier, maintaining: maintaining)
        }

        func observeDelivery(handle: RequestHandle) async -> ExtensionBridge.DeliveryObservationResult {
            calls.withValue { $0.append("observeDelivery") }
            return await bridge.observeDelivery(handle: handle)
        }

        func authorizeResponseAccess(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseAccessResult {
            await bridge.authorizeResponseAccess(handle: handle, configurationKey: configurationKey, access: access)
        }

        func acknowledgeResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult {
            calls.withValue { $0.append("acknowledge") }
            return await bridge.acknowledgeResponse(handle: handle, configurationKey: configurationKey, access: access)
        }
    }
}

import Foundation
import WalletAuthority
import WalletDomain
import WalletRuntimeTestSupport
import XCTest
@testable import WalletFlows

@MainActor
final class PublicFlowBoundaryTests: XCTestCase {
    func testWorkerCanOpenWalletButSiteCannotUseThatRoute() async throws {
        let calls = Calls()
        let dispatcher = makeDispatcher(policy: .native, calls: calls)
        let gate = NativeIngressGate()
        do {
            let site = try gate.admit(transport(subject: "openApp", source: "site"), profileIdentifier: nil)
            defer { site.finish() }
            _ = try await dispatcher.dispatch(site)
            return XCTFail("SECURITY-MUTATION[native.source-role]: Site transport must not open the native wallet")
        } catch NativeIngressGate.Failure.invalidMessage {
        } catch {
            XCTFail("Unexpected admission failure: \(error)")
        }
        let before = await calls.values
        XCTAssertTrue(before.isEmpty)
        let worker = try gate.admit(transport(subject: "openApp", source: "worker"), profileIdentifier: nil)
        defer { worker.finish() }
        let reply = try await dispatcher.dispatch(worker)
        XCTAssertEqual(reply.json["opened"] as? Bool, true)
        let after = await calls.values
        XCTAssertEqual(after, ["open"])
    }

    func testPrivatePopupUsesOnlyItsIsolatedPresentationHandler() async throws {
        let calls = Calls()
        let dispatcher = makeDispatcher(policy: .popup, calls: calls)
        let gate = NativeIngressGate()
        let raw = NSMutableDictionary(dictionary: transport(subject: "getPendingRequests", source: "popup", privateBrowsing: true))
        let request = try gate.admit(raw, profileIdentifier: nil)
        defer { request.finish() }
        raw["subject"] = "openApp"
        raw[WireProtocol.nativeContextKey] = ["source": "worker", "privateBrowsing": false]
        let reply = try await dispatcher.dispatch(request)
        XCTAssertEqual(reply.contract, .popupQueueReply)
        let recorded = await calls.values
        XCTAssertEqual(recorded, ["privatePopup"])
    }

    func testDeferredAndUnavailableRecoveryCannotAppearAsAnEmptyProfile() async throws {
        let gate = NativeIngressGate()
        let calls = Calls()
        for subject in ["getRecoveryRequests", "maintainProfile"] {
            let admission = try gate.admit(transport(subject: subject, source: "worker"), profileIdentifier: UUID())
            defer { admission.finish() }
            let partial = makeDispatcher(policy: .native, calls: calls, bridge: UnavailableBridge(recovery: .partial([])))
            let summary = try await partial.dispatch(admission)
            XCTAssertEqual(summary.contract, .nativeRecoveryReply)
            XCTAssertEqual(summary.json["active"] as? Bool, false)
            XCTAssertEqual(summary.json["hasDeferredRequests"] as? Bool, true)
            XCTAssertEqual(summary.json["completedOrigins"] as? [String], [])
            let unavailable = makeDispatcher(policy: .native, calls: calls)
            let failure = try await unavailable.dispatch(admission)
            XCTAssertEqual(Set(failure.json.keys), ["id", "unavailable"])
            XCTAssertEqual(failure.json["unavailable"] as? Bool, true)
        }
        let recorded = await calls.values
        XCTAssertTrue(recorded.isEmpty)
    }

    func testPollEncodesJournalReceiptWithoutConfigurationAndRejectsMismatchedReceipts() async throws {
        let gate = NativeIngressGate()
        var raw = transport(subject: "pollResponse", source: "site")
        raw["requestToken"] = UUID().uuidString.lowercased()
        raw["configurationKey"] = "https://wallet.example"
        raw["maintenance"] = "none"
        let admission = try gate.admit(raw, profileIdentifier: nil)
        defer { admission.finish() }
        let hash = "0x" + String(repeating: "a", count: 64)
        let receipt: [String: Any] = ["id": 1, "name": "signTransaction", "provider": "ethereum",
                                      "approvalCommitted": true, "kind": "result", "result": hash]
        let dispatcher = makeDispatcher(policy: .popup, calls: Calls(),
                                        poll: .journalReceipt(try XCTUnwrap(WireProtocol.JSONObject(receipt))))
        let reply = try await dispatcher.dispatch(admission)
        XCTAssertEqual(reply.contract, .nativeResponsePollReply)
        XCTAssertEqual(reply.json as NSDictionary, ["id": 1, "journalReceipt": receipt] as NSDictionary)
        for invalid in [["id": 2], ["name": "signPersonalMessage"], ["result": "0x01"]] as [[String: Any]] {
            let object = try XCTUnwrap(WireProtocol.JSONObject(receipt.merging(invalid) { _, value in value }))
            XCTAssertThrowsError(try WireProtocol.Replies.NativeResponsePollReply.journalReceipt(object).encode(id: 1))
        }
    }

    func testDappDispatchKeepsTheAdmittedRequestAndTransportContextAfterInputMutation() async throws {
        let calls = Calls()
        let dispatcher = makeDispatcher(policy: .native, calls: calls, bridge: UnavailableBridge(onEnqueue: {
            await calls.record(request: $0.request, profile: $1, privateBrowsing: $2)
        }))
        let profile = UUID()
        let parameters = NSMutableDictionary(dictionary: ["data": "0x01", "label": "unused"])
        let body = NSMutableDictionary(dictionary: ["address": "", "chainId": "0x1"])
        body["object"] = parameters
        let raw = NSMutableDictionary(dictionary: [
            "id": 37, "name": "signPersonalMessage", "provider": "ethereum", "body": body,
            "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "b", count: 32), "admissionDeadline": 2_000_000_000_000,
            "approvalWindow": ["deadline": 2_000_000_000_000, "remaining": 900_000],
            "workflowVersion": ExtensionBridge.workflowVersion,
            "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 2, "solana": 3]],
            WireProtocol.nativeContextKey: [
                "source": "site", "privateBrowsing": false,
                "site": ["host": "wallet.example", "configurationKey": "https://wallet.example"],
                "document": ["tabId": 1, "frameId": 0, "documentSession": String(repeating: "a", count: 32)],
            ],
        ])
        let gate = NativeIngressGate()
        let admission = try gate.admit(raw, profileIdentifier: profile)
        defer { admission.finish() }
        parameters["data"] = "0x02"
        body["address"] = "changed"
        raw["id"] = 99
        raw["host"] = "other.example"
        raw[WireProtocol.nativeContextKey] = ["source": "worker", "privateBrowsing": true]

        do {
            _ = try await dispatcher.dispatch(admission)
            XCTFail("The fixture bridge must remain unavailable")
        } catch NativeMessageDispatcher.Error.bridgeUnavailable {
        }

        let recorded = await calls.admissions
        let received = try XCTUnwrap(recorded.first)
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(received.request.id, 37)
        XCTAssertEqual(received.request.host, "wallet.example")
        XCTAssertEqual(received.profile, profile)
        XCTAssertFalse(received.privateBrowsing)
        guard case .ethereum(let ethereum) = received.request.body else { return XCTFail("Expected the admitted Ethereum request") }
        XCTAssertEqual(ethereum.address, "")
        XCTAssertEqual(ethereum.parameters?["data"] as? String, "0x01")
        XCTAssertNil(ethereum.parameters?["label"])
        XCTAssertEqual(gate.statistics.ordinary, 1)
    }

    func testDispatchFailureRetainsAdmissionUntilTheCallerFinishes() async throws {
        let gate = NativeIngressGate()
        let admission = try gate.admit(transport(subject: "openApp", source: "worker"), profileIdentifier: nil)
        defer { admission.finish() }
        let dispatcher = makeDispatcher(policy: .popup, calls: Calls())

        do {
            _ = try await dispatcher.dispatch(admission)
            XCTFail("Popup composition must reject native wallet opening")
        } catch NativeMessageDispatcher.Error.unsupportedOperation {
        }

        XCTAssertEqual(gate.statistics.ordinary, 1)
        admission.finish()
        XCTAssertEqual(gate.statistics.retainedBytes, 0)
        XCTAssertEqual(gate.statistics.ordinary, 0)
    }

    func testFullProfileReturnsCorrelatedCapacityErrorWithoutOpeningApproval() async throws {
        let gate = NativeIngressGate()
        var raw = transport(subject: "", source: "site")
        raw.removeValue(forKey: "subject")
        raw.merge([
            "provider": "ethereum", "name": "requestAccounts", "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "b", count: 32), "admissionDeadline": 2_000_000_000_000,
            "approvalWindow": ["deadline": 2_000_000_000_000, "remaining": 900_000],
            "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 0, "solana": 0]],
            "body": ["address": "", "chainId": "0x1"],
        ]) { _, value in value }
        let admission = try gate.admit(raw, profileIdentifier: nil)
        defer { admission.finish() }
        let calls = Calls()
        let dispatcher = makeDispatcher(policy: .native, calls: calls, bridge: UnavailableBridge(enqueueResult: .originCapacityReached))
        let reply = try await dispatcher.dispatch(admission)
        XCTAssertEqual(reply.contract, .nativeResponse)
        XCTAssertEqual(reply.json["id"] as? Int, 1)
        XCTAssertEqual(reply.json["name"] as? String, "requestAccounts")
        XCTAssertEqual(reply.json["provider"] as? String, "ethereum")
        XCTAssertNil(reply.json["requestToken"])
        let error = try XCTUnwrap(reply.json["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, AuthorityMessages.Key.originCapacityReached.rawValue)
        XCTAssertEqual(error["code"] as? Int, -32_005)
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["reason"] as? String, "origin_capacity")
        XCTAssertEqual(data["dispatched"] as? Bool, false)
        let recorded = await calls.values
        XCTAssertTrue(recorded.isEmpty)
    }

    func testTransactionReplayReportsStatusWithoutAHandleOrRPCDetails() async throws {
        let gate = NativeIngressGate()
        var raw = transport(subject: "", source: "site")
        raw.removeValue(forKey: "subject")
        raw.merge([
            "provider": "ethereum", "name": "signTransaction", "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "b", count: 32), "admissionDeadline": 2_000_000_000_000,
            "approvalWindow": ["deadline": 2_000_000_000_000, "remaining": 900_000],
            "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 2, "solana": 3],
                          "ethereumNonceEpoch": String(repeating: "c", count: 64)],
            "body": ["address": "0x0000000000000000000000000000000000000001", "chainId": "0x1",
                     "object": ["to": "0x0000000000000000000000000000000000000002"]],
        ]) { _, value in value }
        let admission = try gate.admit(raw, profileIdentifier: nil)
        defer { admission.finish() }
        let cases: [(ExtensionBridge.EnqueueResult, AuthorityMessages.Key)] = [
            (.submissionUnknown, .transactionSubmissionUnknownWithoutID), (.submissionRejected, .failedToSend), (.rejected, .somethingWentWrong),
        ]
        for (result, message) in cases {
            let calls = Calls()
            let dispatcher = makeDispatcher(policy: .native, calls: calls, bridge: UnavailableBridge(enqueueResult: result))
            let reply = try await dispatcher.dispatch(admission)
            XCTAssertEqual(reply.contract, .nativeResponse)
            let error = try XCTUnwrap(reply.json["error"] as? [String: Any])
            XCTAssertEqual(error["message"] as? String, message.rawValue)
            XCTAssertEqual(error["code"] as? Int, ProviderResponseError.internalErrorCode)
            XCTAssertNil(error["data"])
            XCTAssertNil(reply.json["requestToken"])
            XCTAssertNil(reply.json["result"])
            let recorded = await calls.values
            XCTAssertTrue(recorded.isEmpty)
        }
        let version = try XCTUnwrap(RequestAuthorityVersion(rawValue: raw["authority"]))
        for (failure, code) in [(TransactionParsingError.invalidParameters, -32_602), (.unsupportedTransactionType, 4200)] {
            let dispatcher = makeDispatcher(policy: .native, calls: Calls(), bridge: UnavailableBridge(enqueueResult: .invalidTransaction(failure)))
            let reply = try await dispatcher.dispatch(admission)
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? Int, code)
            XCTAssertNil(reply.json["requestToken"])
        }
        let state = RequestAuthoritySnapshot(version: version, ethereumAccount: nil, ethereumChainId: "0x1", solanaAccount: nil)
        let refusals: [(ExtensionBridge.EnqueueResult, String)] = [
            (.expired, "expired"), (.unauthorized(state), "unauthorized"),
            (.unauthorized(state, staleNonceEpoch: true), "staleNonceEpoch"),
        ]
        for (result, reason) in refusals {
            let dispatcher = makeDispatcher(policy: .native, calls: Calls(), bridge: UnavailableBridge(enqueueResult: result))
            let reply = try await dispatcher.dispatch(admission)
            XCTAssertEqual(reply.contract, .nativeAdmissionRefusal)
            XCTAssertEqual(Set(reply.json.keys), ["admissionRefusal", "reply"])
            XCTAssertEqual(reply.json["admissionRefusal"] as? String, reason)
            let payload = try XCTUnwrap(reply.json["reply"] as? [String: Any])
            let terminal = payload["response"] as? [String: Any] ?? payload
            let error = try XCTUnwrap(terminal["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, reason == "expired" ? 4001 : 4100)
            XCTAssertNil(error["data"])
        }
        raw["approvalWindow"] = ["deadline": 2_000_000_000_000, "remaining": 0]
        raw["replayOnly"] = true
        let replay = try gate.admit(raw, profileIdentifier: nil)
        defer { replay.finish() }
        let dispatcher = makeDispatcher(policy: .native, calls: Calls(), bridge: UnavailableBridge(enqueueResult: .rejected))
        let refusal = try await dispatcher.dispatch(replay)
        XCTAssertEqual(refusal.contract, .nativeAdmissionRefusal)
        XCTAssertEqual(refusal.json["admissionRefusal"] as? String, "expired")
    }

    func testSolanaAdmissionRefusalsOnlyWrapBroadcasts() async throws {
        let gate = NativeIngressGate()
        var raw = transport(subject: "", source: "site")
        raw.removeValue(forKey: "subject")
        raw.merge([
            "provider": "solana", "host": "wallet.example", "configurationKey": "https://wallet.example",
            "enqueueAttempt": String(repeating: "b", count: 32), "admissionDeadline": 2_000_000_000_000,
            "approvalWindow": ["deadline": 2_000_000_000_000, "remaining": 900_000],
            "authority": ["context": String(repeating: "a", count: 64), "revisions": ["ethereum": 2, "solana": 3]],
            "body": ["publicKey": String(repeating: "1", count: 32), "object": ["params": ["message": "00"]]],
        ]) { _, value in value }
        let version = try XCTUnwrap(RequestAuthorityVersion(rawValue: raw["authority"]))
        let state = RequestAuthoritySnapshot(version: version, ethereumAccount: nil, ethereumChainId: "0x1", solanaAccount: nil)
        let cases: [(ExtensionBridge.EnqueueResult, String, WireProtocol.Message)] = [
            (.expired, "expired", .nativeResponse), (.unauthorized(state), "unauthorized", .nativeDelivery),
        ]
        for (method, broadcasts) in [("signTransaction", false), ("signAndSendTransaction", true)] {
            raw["name"] = method
            let admission = try gate.admit(raw, profileIdentifier: nil)
            defer { admission.finish() }
            for (result, reason, contract) in cases {
                let dispatcher = makeDispatcher(policy: .popup, calls: Calls(), bridge: UnavailableBridge(enqueueResult: result))
                let reply = try await dispatcher.dispatch(admission)
                XCTAssertEqual(reply.contract, broadcasts ? .nativeAdmissionRefusal : contract)
                XCTAssertEqual(reply.json["admissionRefusal"] as? String, broadcasts ? reason : nil)
                let delivery = reply.json["reply"] as? [String: Any] ?? reply.json
                XCTAssertTrue(WireProtocol.validate(contract, value: delivery))
                let terminal = delivery["response"] as? [String: Any] ?? delivery
                XCTAssertEqual(terminal["provider"] as? String, "solana")
                XCTAssertEqual(terminal["name"] as? String, method)
                XCTAssertEqual(terminal["id"] as? Int, admission.id)
            }
        }
    }

    func testCancellationKeepsTheDispatchLeaseUntilTheDependencyExits() async throws {
        let gate = NativeIngressGate()
        let entered = TestGate<Void>()
        let exit = TestGate<Void>()
        defer { exit.resolve(()) }
        let dispatcher = makeDispatcher(policy: .native, calls: Calls(), openApp: {
            entered.resolve(())
            await exit.wait()
            return true
        })
        let raw = transport(subject: "openApp", source: "worker")
        let task = Task {
            let admission = try gate.admit(raw, profileIdentifier: nil)
            defer { admission.finish() }
            return try await dispatcher.dispatch(admission)
        }
        await entered.wait()
        task.cancel()
        XCTAssertEqual(gate.statistics.ordinary, 1)
        XCTAssertGreaterThan(gate.statistics.retainedBytes, 0)
        exit.resolve(())
        _ = try await task.value
        XCTAssertEqual(gate.statistics.ordinary, 0)
        XCTAssertEqual(gate.statistics.retainedBytes, 0)
    }

    func testRPCDispatchTransfersAdmissionOnlyWhenTheRPCServiceDecides() async throws {
        let gate = NativeIngressGate()
        let rpc = SuspendedRPC()
        defer { rpc.admit.resolve(()); rpc.exit.resolve(()) }
        let dispatcher = makeDispatcher(policy: .native, calls: Calls(), rpc: rpc)
        var raw = transport(subject: "rpc", source: "site")
        raw["body"] = "{}"
        raw["chainId"] = "0x1"
        let task = Task {
            let admission = try gate.admit(raw, profileIdentifier: nil)
            defer { admission.finish() }
            return try await dispatcher.dispatch(admission)
        }
        await rpc.entered.wait()
        XCTAssertEqual(gate.statistics.inspecting, 1)
        XCTAssertGreaterThan(gate.statistics.retainedBytes, 0)
        rpc.admit.resolve(())
        await rpc.handedOff.wait()
        XCTAssertEqual(gate.statistics.inspecting, 0)
        XCTAssertEqual(gate.statistics.retainedBytes, 0)

        let ordinary = try gate.admit(transport(subject: "openApp", source: "worker"), profileIdentifier: nil)
        defer { ordinary.finish() }
        rpc.exit.resolve(())
        let response = try await task.value
        XCTAssertEqual(response.json["id"] as? Int, 1)
        XCTAssertEqual(gate.statistics.ordinary, 1)
        ordinary.finish()
        XCTAssertEqual(gate.statistics.retainedBytes, 0)
    }

    private func makeDispatcher(
        policy: NativeMessageDispatcher.ApprovalPolicy,
        calls: Calls,
        bridge: any NativeMessageBridge = UnavailableBridge(),
        rpc: any PublicRPCForwarding = UnavailableRPC(),
        poll: ExtensionBridge.ResponseReadResult = .unavailable,
        openApp: (@Sendable () async -> Bool)? = nil
    ) -> NativeMessageDispatcher {
        NativeMessageDispatcher(policy: policy, dependencies: .init(
            bridge: bridge,
            materialize: { _ in await calls.record("materialize"); return .unavailable },
            reconcile: { _, _ in await calls.record("reconcile"); return .unavailable },
            pollResponse: { _, _, _, _ in await calls.record("poll"); return poll },
            rpc: rpc,
            popup: { _, _ in await calls.record("popup"); return .queueUnavailable },
            privatePopup: { _ in await calls.record("privatePopup"); return .queueUnavailable },
            openApp: openApp ?? { await calls.record("open"); return true },
            invalidateNetworkCache: {}
        ), messages: AuthorityMessages(values: Dictionary(uniqueKeysWithValues:
            AuthorityMessages.Key.allCases.map { ($0, $0.rawValue) })))
    }

    private func transport(subject: String, source: String, privateBrowsing: Bool = false) -> [String: Any] {
        var context: [String: Any] = ["source": source, "privateBrowsing": privateBrowsing]
        if source == "site" {
            context["site"] = ["host": "wallet.example", "configurationKey": "https://wallet.example"]
            context["document"] = ["tabId": 1, "frameId": 0, "documentSession": "0123456789abcdef0123456789abcdef"]
        }
        return [
            "id": 1, "subject": subject, "workflowVersion": ExtensionBridge.workflowVersion,
            WireProtocol.nativeContextKey: context,
        ]
    }
}

private actor Calls {
    struct Admission: Sendable {
        let request: SafariRequest
        let profile: UUID?
        let privateBrowsing: Bool
    }

    private(set) var values = [String]()
    private(set) var admissions = [Admission]()
    func record(_ value: String) { values.append(value) }
    func record(request: SafariRequest, profile: UUID?, privateBrowsing: Bool) {
        admissions.append(Admission(request: request, profile: profile, privateBrowsing: privateBrowsing))
    }
}

private struct UnavailableRPC: PublicRPCForwarding {
    func forward(
        id: Int, chainId: String, body: String, scope: RPCScope,
        onAdmissionDecision: @escaping @Sendable () -> Void
    ) async -> RPCResponseToExtension {
        onAdmissionDecision()
        return RPCResponseToExtension(upstream: ["id": id, "error": ["code": -32603, "message": "Unavailable"]], expectedResponseID: id)!
    }
}

private struct UnavailableBridge: NativeMessageBridge {
    var enqueueResult: ExtensionBridge.EnqueueResult = .unavailable
    var recovery: ExtensionBridge.RecoveryRequestsResult = .unavailable
    var onEnqueue: @Sendable (ExtensionBridge.Ingress, UUID?, Bool) async -> Void = { _, _, _ in }

    func enqueue(ingress: ExtensionBridge.Ingress, profileIdentifier: UUID?, privateBrowsing: Bool) async -> ExtensionBridge.EnqueueResult {
        await onEnqueue(ingress, profileIdentifier, privateBrowsing)
        return enqueueResult
    }
    func configurationSnapshot(configurationKey: String, profileIdentifier: UUID?, includeNonceEpoch: Bool) async -> ExtensionBridge.AuthorityReadResult { .unavailable }
    func revoke(configurationKey: String, provider: InpageProvider, attempt: String, expected: RequestAuthorityVersion,
                profileIdentifier: UUID?) async -> ExtensionBridge.AuthorityMutationResult { .unavailable }
    func confirmResponseStatus(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseStatusResult { .unavailable }
    func applyCompletedResponses(_ items: [InternalSafariRequest.CompletionIdentity], profileIdentifier: UUID?) async -> [ExtensionBridge.CompletionResult]? { nil }
    func releaseResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult { .retryablePersistenceFailure }
    func takeConfigurationNotifications(
        profileIdentifier: UUID?,
        includeRetries: Bool,
        cycleToken: String
    ) async -> [ConfigurationNotification]? { nil }
    func acknowledgeConfigurationNotifications(_ tokens: [UUID], profileIdentifier: UUID?) async -> ExtensionBridge.StoreMutationResult { .retryablePersistenceFailure }
    func listRecoveryRequests(profileIdentifier: UUID?, maintaining: Bool) async -> ExtensionBridge.RecoveryRequestsResult { recovery }
    func observeDelivery(handle: RequestHandle) async -> ExtensionBridge.DeliveryObservationResult { .unavailable }
    func authorizeResponseAccess(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.ResponseAccessResult { .unavailable }
    func acknowledgeResponse(handle: RequestHandle, configurationKey: String, access: NativeRequestContext.ResponseAccess) async -> ExtensionBridge.StoreMutationResult { .retryablePersistenceFailure }
}

private struct SuspendedRPC: PublicRPCForwarding {
    let entered = TestGate<Void>()
    let admit = TestGate<Void>()
    let handedOff = TestGate<Void>()
    let exit = TestGate<Void>()

    func forward(
        id: Int, chainId: String, body: String, scope: RPCScope,
        onAdmissionDecision: @escaping @Sendable () -> Void
    ) async -> RPCResponseToExtension {
        entered.resolve(())
        await admit.wait()
        onAdmissionDecision()
        handedOff.resolve(())
        await exit.wait()
        onAdmissionDecision()
        return RPCResponseToExtension(upstream: ["id": id, "result": "0x1"], expectedResponseID: id)!
    }
}
